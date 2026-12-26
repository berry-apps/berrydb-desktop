import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// The app's one confirmation dialog for writes, SQL and NoSQL alike.
/// `ProtectionGate` decides whether to ask and what a typed confirmation
/// must match; this type only shows the request and reports the answer.
/// It lists every statement of the request in a scrollable view, counts
/// them by effect, and names the connection and database, so a batch on
/// production is approved once for what it really contains.
public struct AlertWritePrompter: WritePrompter {
    public init() {}

    public func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        await MainActor.run { Self.run(prompt) }
    }

    public func explain(_ refusal: ReadOnlyRefusal, on target: WriteTarget) async {
        await MainActor.run {
            let openSettings = WorkspaceViewModel.protectionEditor(ofSession: target.sessionID)
            let alert = NSAlert()
            alert.messageText = L("Nothing was sent")
            alert.informativeText = DriverError.refusedReadOnly(refusal).localizedDescription + "\n\n" + Self.location(of: target)
            alert.addButton(withTitle: L("OK"))
            if openSettings != nil { alert.addButton(withTitle: L("Connection Settings…")) }
            if alert.runModal() == .alertSecondButtonReturn { openSettings?() }
        }
    }

    @MainActor
    private static func run(_ prompt: WritePrompt) -> WritePromptAnswer {
        let message: String
        switch prompt.level {
        case .safe: return .approved(typed: nil)
        case .confirm(let reason), .typedConfirm(_, let reason):
            message = switch (prompt.sessionAction, prompt.session?.operation) {
            case (_?, _?): L("This stops an operation of another client.")
            case (.cancelStatement?, nil): L("This cancels the statement of another database session. The session stays open.")
            default: Self.message(for: reason)
            }
        }
        var lines = [location(of: prompt)]
        if let session = prompt.session {
            lines += Self.lines(about: session, prompt.sessionAction)
        } else if let summary = effectSummary(prompt.operations) {
            lines.append(summary)
        }
        if let name = prompt.scriptName {
            let size = prompt.byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            lines.append(size.map { "\(name) (\($0))" } ?? name)
        }
        lines += WriteEstimateText.lines(for: prompt)
        lines += objectLines(prompt)
        lines += parameterLines(prompt.parameters)
        if let note = prompt.note { lines.append(note) }
        lines.append(levelText(of: prompt.protection))
        guard let typed = ask(
            message: message,
            details: lines.joined(separator: "\n"),
            statements: prompt.operations.map(\.display), label: prompt.protection.label,
            typedName: prompt.expectedTypedName, action: prompt.sessionAction, approval: approvalTitle(for: prompt),
            critical: prompt.expectedTypedName != nil || prompt.isProduction,
            openSettings: WorkspaceViewModel.protectionEditor(ofSession: prompt.target.sessionID)
        ) else { return .declined }
        return .approved(typed: typed)
    }

    /// Who and what `action` meets, and what it cannot do.
    static func lines(about session: SessionSnapshot, _ action: SessionAction?) -> [String] {
        var lines = ProcessListText.details(of: session)
        if session.operation?.mayGoOnOnShards == true {
            lines.append(L("This may be a write on a sharded cluster. It stops at the router the app is connected to; the shards may go on with it."))
        }
        if action == .endSession, session.transactionAge != nil {
            lines.append(L("Its open transaction will be undone. That can take a while, and its locks stay until it is done."))
        }
        return lines
    }

    /// The button that approves, called by what it does.
    static func approvalTitle(for prompt: WritePrompt) -> String {
        if let action = prompt.sessionAction { return ProcessListText.title(of: action, on: prompt.session) }
        guard case .rowImport(let rows)? = prompt.estimate else { return L("Run Statement") }
        return rows.mode == .replace ? replaceTitle : L("Import")
    }

    private static var replaceTitle: String { L("Replace Rows") }

    /// Return is pressed out of habit, and rows that were replaced cannot be
    /// brought back once they are saved. So it cancels there, as Escape does.
    @MainActor
    static func setReturn(of alert: NSAlert, approval: String) {
        guard approval == replaceTitle, let approve = alert.buttons.first, let decline = alert.buttons.dropFirst().first else { return }
        approve.keyEquivalent = ""
        approve.hasDestructiveAction = true
        decline.keyEquivalent = "\r"
        alert.answerEscape(with: decline)
    }

    /// Nil when cancelled; otherwise the typed text, or nil text when no
    /// name was asked for. A wrong name clears the field and asks again, so
    /// a typo does not throw away the whole run.
    @MainActor
    private static func ask(
        message: String, details: String, statements: [String], label: EnvironmentLabel?, typedName: String?, action: SessionAction?,
        approval: String, critical: Bool, openSettings: (@MainActor () -> Void)?
    ) -> String?? {
        let alert = NSAlert()
        alert.alertStyle = critical ? .critical : .warning
        alert.messageText = message
        var informative = details
        if let typedName {
            informative += "\n\n" + String(localized: "Type “\(typedName)” to confirm.", bundle: berryModuleBundle)
        }
        alert.informativeText = informative

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        // The "Show All" button's target; NSButton holds its target weakly.
        var expander: ShowAllStatements?
        if let label { stack.addArrangedSubview(NSHostingView(rootView: EnvironmentBadge(label: label))) }
        if !statements.isEmpty {
            let list = statementList(statements)
            stack.addArrangedSubview(list.view)
            expander = list.expander
        }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        if let typedName {
            field.placeholderString = typedName
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 360).isActive = true
            stack.addArrangedSubview(field)
        }
        if !stack.arrangedSubviews.isEmpty {
            stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
            alert.accessoryView = stack
        }
        alert.addButton(withTitle: approval)
        // "Cancel" beside "Cancel Statement" would read as the same thing.
        let decline = alert.addButton(withTitle: action == .cancelStatement ? L("Keep Running") : L("Cancel"))
        decline.keyEquivalent = "\u{1b}"
        if openSettings != nil {
            alert.addButton(withTitle: L("Connection Settings…")).toolTip = L("Runs nothing and opens the settings of this connection.")
        }
        if typedName != nil { alert.window.initialFirstResponder = field }
        setReturn(of: alert, approval: approval)

        return withExtendedLifetime(expander) {
            while true {
                let answer = alert.runModal()
                if answer == .alertThirdButtonReturn { openSettings?() }
                guard answer == .alertFirstButtonReturn else { return nil }
                guard let typedName else { return .some(nil) }
                if field.stringValue == typedName { return .some(field.stringValue) }
                field.stringValue = ""
            }
        }
    }

    /// The request's statements, each shortened to one line of at most 200
    /// characters, in a scrollable view. The first 50 show at once; "Show
    /// All" fills in the rest, so a large batch does not lay out thousands of
    /// lines before the dialog can appear.
    @MainActor
    private static func statementList(_ statements: [String]) -> (view: NSView, expander: ShowAllStatements?) {
        let scroll = NSTextView.scrollableTextView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: 360).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: statements.count > 3 ? 160 : 70).isActive = true
        scroll.borderType = .bezelBorder
        guard let textView = scroll.documentView as? NSTextView else { return (scroll, nil) }
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)

        let shownAtOnce = 50
        textView.string = shortened(statements.prefix(shownAtOnce))
        guard statements.count > shownAtOnce else { return (scroll, nil) }
        textView.string += "\n" + String(localized: "…and \(statements.count - shownAtOnce) more", bundle: berryModuleBundle)
        let expander = ShowAllStatements(textView: textView, statements: statements)
        let button = NSButton(
            title: String(localized: "Show All \(statements.count) Statements", bundle: berryModuleBundle),
            target: expander, action: #selector(ShowAllStatements.showAll(_:))
        )
        button.bezelStyle = .inline
        let column = NSStackView(views: [scroll, button])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        return (column, expander)
    }

    fileprivate static func shortened<S: Sequence>(_ statements: S) -> String where S.Element == String {
        statements.map { statement in
            let line = statement.split(whereSeparator: \.isNewline).joined(separator: " ")
            return line.count > 200 ? String(line.prefix(200)) + "…" : line
        }.joined(separator: "\n")
    }

    /// What the statements create or change by name, and how often a batch
    /// runs.
    static func objectLines(_ prompt: WritePrompt) -> [String] {
        let shown = 6
        let changes = prompt.operations.lazy.filter { $0.effect == .schemaChange }.map(\.display).uniqued()
        let objects = changes.compactMap { CreatedObject($0, driver: prompt.target.driver) }.uniqued()
        var lines = objects.prefix(shown).map { object in
            switch object.change {
            case .creates: L("Creates \(object.name)")
            case .createsOrReplaces: L("Creates or replaces \(object.name)")
            case .changes: L("Changes \(object.name)")
            }
        }
        if objects.count > shown {
            lines.append(String(localized: "…and \(objects.count - shown) more", bundle: berryModuleBundle))
        }
        var repeats = prompt.batchRepeats
        if case .script(let script)? = prompt.estimate { repeats += script.batchRepeats }
        return lines + repeats.map { L("GO \($0) runs its batch \($0) times.") }
    }

    /// The values the statements run with. A long one is cut, and past
    /// twelve only their number is told.
    static func parameterLines(_ parameters: [TypedParameter]) -> [String] {
        guard !parameters.isEmpty else { return [] }
        let shown = 12
        var lines = parameters.prefix(shown).map { "\($0.name) = \(text(of: $0.value))" }
        if parameters.count > shown {
            lines.append(String(localized: "…and \(parameters.count - shown) more", bundle: berryModuleBundle))
        }
        return [L("Parameter values:")] + lines
    }

    private static func text(of value: SQLParameter) -> String {
        switch value {
        case .null: return "NULL"
        case .bool(let value): return String(value)
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .text(let value):
            let line = value.split(whereSeparator: \.isNewline).joined(separator: " ")
            return "“" + (line.count > 80 ? line.prefix(80) + "…" : line) + "”"
        }
    }

    private static func location(of prompt: WritePrompt) -> String {
        let place = location(of: prompt.target)
        guard let label = prompt.protection.label else { return place }
        return place + " — " + (label == .production ? String(localized: "PRODUCTION", bundle: berryModuleBundle) : label.title)
    }

    static func location(of target: WriteTarget) -> String {
        let connection = target.connectionName
        if target.isDatabaseUnknown {
            return String(localized: "Connection “\(connection)”, database not known", bundle: berryModuleBundle)
        }
        if let database = target.databaseName, !database.isEmpty {
            return String(localized: "Connection “\(connection)”, database “\(database)”", bundle: berryModuleBundle)
        }
        return String(localized: "Connection “\(connection)”", bundle: berryModuleBundle)
    }

    /// When the connection asks, so that a question too many or too few can be
    /// traced to its setting.
    static func levelText(of protection: ConnectionProtection) -> String {
        let level = switch protection.confirmation {
        case .everyWrite where protection.isProduction: L("A production connection asks before every write.")
        case .everyWrite: L("This connection asks before every write.")
        case .destructive: L("This connection asks before statements that delete or drop something.")
        case .never: L("This connection asks only before a session is ended, an account is dropped, a database is emptied or a log is cleared.")
        }
        return protection.asksForOwner ? level + " " + L("macOS then asks for Touch ID or the password.") : level
    }

    /// "3 deletes, 1 drop" for the operations that change something. Nil
    /// when there is nothing to count, such as a script.
    static func effectSummary(_ operations: [ClassifiedOperation]) -> String? {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for operation in operations {
            guard let label = label(for: operation.effect) else { continue }
            if counts[label] == nil { order.append(label) }
            counts[label, default: 0] += 1
        }
        guard !order.isEmpty else { return nil }
        return order.map { "\(counts[$0] ?? 0) × \($0)" }.joined(separator: ", ")
    }

    private static func label(for effect: WriteEffect) -> String? {
        switch effect {
        case .read, .statistics, .transactionControl, .sessionState: nil
        case .lockingRead: String(localized: "locking read", bundle: berryModuleBundle)
        case .dataWrite(.insert, _): "INSERT"
        case .dataWrite(.update, _): "UPDATE"
        case .dataWrite(.delete, _): "DELETE"
        case .dataWrite(.merge, _): "MERGE"
        case .dataWrite(.replace, _): "REPLACE"
        case .dataLossDDL: String(localized: "column or constraint drop", bundle: berryModuleBundle)
        case .schemaChange: String(localized: "schema change", bundle: berryModuleBundle)
        case .schemaDrop(.drop): "DROP"
        case .schemaDrop(.truncate): "TRUNCATE"
        case .schemaDrop(.database): String(localized: "database emptied", bundle: berryModuleBundle)
        case .schemaDrop(.server): String(localized: "all databases emptied", bundle: berryModuleBundle)
        case .schemaDrop(.records): String(localized: "server record cleared", bundle: berryModuleBundle)
        case .privilege: String(localized: "privilege change", bundle: berryModuleBundle)
        case .accountDrop: String(localized: "account drop", bundle: berryModuleBundle)
        case .sessionControl: String(localized: "session termination", bundle: berryModuleBundle)
        case .serverSideEffect: String(localized: "server-side effect", bundle: berryModuleBundle)
        case .serverWide(.stop): String(localized: "server stop", bundle: berryModuleBundle)
        case .serverWide(.swapDatabases): String(localized: "databases swapped", bundle: berryModuleBundle)
        case .procedural: String(localized: "procedure or block", bundle: berryModuleBundle)
        case .unknown: String(localized: "unrecognized statement", bundle: berryModuleBundle)
        }
    }

    static func message(for reason: DangerReason) -> String {
        switch reason {
        case .updateWithoutWhere:
            String(localized: "UPDATE without WHERE — every row will be modified.", bundle: berryModuleBundle)
        case .deleteWithoutWhere:
            String(localized: "DELETE without WHERE — every row will be deleted.", bundle: berryModuleBundle)
        case .writeOnProduction:
            String(localized: "Write statement on a PRODUCTION connection.", bundle: berryModuleBundle)
        case .dropOnProduction:
            String(localized: "DROP on a PRODUCTION connection.", bundle: berryModuleBundle)
        case .truncateOnProduction:
            String(localized: "TRUNCATE on a PRODUCTION connection.", bundle: berryModuleBundle)
        case .deleteData:
            String(localized: "This DELETE will remove data.", bundle: berryModuleBundle)
        case .dropObject:
            String(localized: "DROP removes the object, with the data in it if it holds any.", bundle: berryModuleBundle)
        case .truncateTable:
            String(localized: "TRUNCATE removes every row in the table.", bundle: berryModuleBundle)
        case .deleteBatch(let count):
            String(localized: "This run contains \(count) data-deleting statement(s). Run them all?", bundle: berryModuleBundle)
        case .dropColumn:
            String(localized: "This drops a constraint, or a column with the data in it.", bundle: berryModuleBundle)
        case .terminateSession:
            String(localized: "This ends another database session.", bundle: berryModuleBundle)
        case .stopServer:
            String(localized: "This stops the server for everyone, or lets another one take over from it.", bundle: berryModuleBundle)
        case .dropAccount:
            String(localized: "This drops a database account.", bundle: berryModuleBundle)
        case .emptyDatabase:
            String(localized: "This removes every key of the database.", bundle: berryModuleBundle)
        case .emptyServer:
            String(localized: "This removes or replaces every key of ALL databases of the server, whichever one is chosen.", bundle: berryModuleBundle)
        case .swapDatabases:
            String(localized: "This swaps two whole databases for every client of the server.", bundle: berryModuleBundle)
        case .clearRecords:
            String(localized: "This clears a record that the server keeps, for everyone who looks at it.", bundle: berryModuleBundle)
        case .unrecognizedOnProduction:
            String(localized: "Statement not recognized as a read on a PRODUCTION connection.", bundle: berryModuleBundle)
        case .write:
            String(localized: "This statement writes.", bundle: berryModuleBundle)
        case .unrecognized:
            String(localized: "This statement is not recognized as a read.", bundle: berryModuleBundle)
        case .batch(let count):
            String(localized: "Run \(count) statements that write?", bundle: berryModuleBundle)
        case .script(let name):
            String(localized: "Run the script “\(name)”?", bundle: berryModuleBundle)
        case .importRows(let table):
            String(localized: "Import rows into “\(table)”?", bundle: berryModuleBundle)
        case .externalTool(let tool, destructive: false):
            String(localized: "Run \(tool)?", bundle: berryModuleBundle)
        case .externalTool(let tool, destructive: true):
            String(localized: "Run \(tool)? It drops or deletes existing data.", bundle: berryModuleBundle)
        case .externalToolOnProduction(let tool, destructive: false):
            String(localized: "Run \(tool) on a PRODUCTION connection?", bundle: berryModuleBundle)
        case .externalToolOnProduction(let tool, destructive: true):
            String(localized: "Run \(tool) on a PRODUCTION connection? It drops or deletes existing data.", bundle: berryModuleBundle)
        case .highPrivilegeGrant(let names):
            String(
                localized: "Grant \(names.joined(separator: ", ")) on a PRODUCTION connection? It reaches the whole server, not only one database.",
                bundle: berryModuleBundle
            )
        case .batchOnProduction(let count):
            String(localized: "Run \(count) statements on a PRODUCTION connection?", bundle: berryModuleBundle)
        case .scriptOnProduction:
            String(localized: "Run a script on a PRODUCTION connection?", bundle: berryModuleBundle)
        case .importOnProduction:
            String(localized: "Import rows on a PRODUCTION connection?", bundle: berryModuleBundle)
        case .replaceRows(let table):
            String(localized: "Replace every row of “\(table)”?", bundle: berryModuleBundle)
        }
    }

}

/// Target of the dialog's "Show All" button, kept alive while the dialog
/// runs.
@MainActor
private final class ShowAllStatements: NSObject {
    private weak var textView: NSTextView?
    private let statements: [String]

    init(textView: NSTextView, statements: [String]) {
        self.textView = textView
        self.statements = statements
    }

    @objc func showAll(_ sender: NSButton) {
        textView?.string = AlertWritePrompter.shortened(statements)
        sender.isHidden = true
    }
}
