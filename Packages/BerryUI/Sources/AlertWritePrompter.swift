import AppKit
import BerryCore
import BerryDataSourceKit
import BerryDriverKit

/// The app's one confirmation dialog for writes, SQL and NoSQL alike.
/// `ProtectionGate` decides whether to ask and what a typed confirmation
/// must match; this type only shows the request and reports the answer.
/// It lists every statement of the request in a scrollable view, counts
/// them by effect, and names the connection and database, so a batch on
/// production is approved once for what it really contains.
public struct AlertWritePrompter: WritePrompter, DataSourceWriteConfirming {
    public init() {}

    public func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        await MainActor.run { Self.run(prompt) }
    }

    public func confirm(_ level: DataSourceDangerLevel, preview: String) async -> Bool {
        switch level {
        case .safe:
            return true
        case .confirm(let reason):
            return await MainActor.run {
                Self.ask(message: Self.message(for: reason), details: Self.snippet(preview), typedName: nil, critical: false) != nil
            }
        case .typedConfirm(let objectName, let reason):
            return await MainActor.run {
                Self.ask(message: Self.message(for: reason), details: Self.snippet(preview), typedName: objectName, critical: true) != nil
            }
        }
    }

    @MainActor
    private static func run(_ prompt: WritePrompt) -> WritePromptAnswer {
        let message: String
        switch prompt.level {
        case .safe: return .approved(typed: nil)
        case .confirm(let reason), .typedConfirm(_, let reason): message = Self.message(for: reason)
        }
        var lines = [location(of: prompt)]
        if let session = prompt.session { lines += ProcessListText.details(of: session) }
        if let summary = effectSummary(prompt.operations) { lines.append(summary) }
        if let name = prompt.scriptName {
            let size = prompt.byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            lines.append(size.map { "\(name) (\($0))" } ?? name)
        }
        lines += WriteEstimateText.lines(for: prompt)
        guard let typed = ask(
            message: message,
            details: lines.joined(separator: "\n"),
            statements: prompt.operations.map(\.display),
            typedName: prompt.expectedTypedName,
            critical: prompt.expectedTypedName != nil || prompt.isProduction
        ) else { return .declined }
        return .approved(typed: typed)
    }

    /// Nil when cancelled; otherwise the typed text, or nil text when no
    /// name was asked for. A wrong name clears the field and asks again, so
    /// a typo does not throw away the whole run.
    @MainActor
    private static func ask(
        message: String, details: String, statements: [String] = [], typedName: String?, critical: Bool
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
        alert.addButton(withTitle: String(localized: "Run Statement", bundle: berryModuleBundle))
        alert.addButton(withTitle: String(localized: "Cancel", bundle: berryModuleBundle))
        if typedName != nil { alert.window.initialFirstResponder = field }

        return withExtendedLifetime(expander) {
            while true {
                guard alert.runModal() == .alertFirstButtonReturn else { return nil }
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

    private static func location(of prompt: WritePrompt) -> String {
        let connection = prompt.target.connectionName
        let place: String
        if let database = prompt.target.databaseName, !database.isEmpty {
            place = String(localized: "Connection “\(connection)”, database “\(database)”", bundle: berryModuleBundle)
        } else {
            place = String(localized: "Connection “\(connection)”", bundle: berryModuleBundle)
        }
        return prompt.isProduction ? place + " — " + String(localized: "PRODUCTION", bundle: berryModuleBundle) : place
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
        case .privilege: String(localized: "privilege change", bundle: berryModuleBundle)
        case .accountDrop: String(localized: "account drop", bundle: berryModuleBundle)
        case .sessionControl: String(localized: "session termination", bundle: berryModuleBundle)
        case .serverSideEffect: String(localized: "server-side effect", bundle: berryModuleBundle)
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
            String(localized: "DROP removes the object and its data.", bundle: berryModuleBundle)
        case .truncateTable:
            String(localized: "TRUNCATE removes every row in the table.", bundle: berryModuleBundle)
        case .deleteBatch(let count):
            String(localized: "This run contains \(count) data-deleting statement(s). Run them all?", bundle: berryModuleBundle)
        case .dropColumn:
            String(localized: "This drops a column or constraint and the data in it.", bundle: berryModuleBundle)
        case .terminateSession:
            String(localized: "This ends another database session.", bundle: berryModuleBundle)
        case .dropAccount:
            String(localized: "This drops a database account.", bundle: berryModuleBundle)
        case .unrecognizedOnProduction:
            String(localized: "Statement not recognized as a read on a PRODUCTION connection.", bundle: berryModuleBundle)
        case .externalToolOnProduction(let tool, destructive: false):
            String(localized: "Run \(tool) on a PRODUCTION connection?", bundle: berryModuleBundle)
        case .externalToolOnProduction(let tool, destructive: true):
            String(localized: "Run \(tool) on a PRODUCTION connection? It drops or deletes existing data.", bundle: berryModuleBundle)
        case .batchOnProduction(let count):
            String(localized: "Run \(count) statements on a PRODUCTION connection?", bundle: berryModuleBundle)
        case .scriptOnProduction:
            String(localized: "Run a script on a PRODUCTION connection?", bundle: berryModuleBundle)
        }
    }

    private static func message(for reason: DataSourceDangerReason) -> String {
        switch reason {
        case .deleteWithoutFilter:
            String(localized: "This deletes every document/point in the collection — there is no filter.", bundle: berryModuleBundle)
        case .updateWithoutFilter:
            String(localized: "This updates every document in the collection — there is no filter.", bundle: berryModuleBundle)
        case .dropCollection:
            String(localized: "This permanently removes the collection and all its documents.", bundle: berryModuleBundle)
        case .dropIndex:
            String(localized: "This drops an index — queries relying on it may slow down until it's recreated.", bundle: berryModuleBundle)
        }
    }

    private static func snippet(_ text: String) -> String {
        text.count > 800 ? String(text.prefix(800)) + "…" : text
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
