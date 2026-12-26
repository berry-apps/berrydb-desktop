import BerryCore
import BerryDriverKit
import SwiftUI

/// Why a statement failed, in the words of the server or the app, first and
/// ready to be read or copied. Shared by every query tab and the plans.
struct QueryErrorView: View {
    let failure: QueryFailure
    /// The line it happened on.
    var place: ErrorExcerpt?
    /// Moves the caret to the place, or to the statement when the server
    /// named none. Nil when the editor marks neither.
    var goToPlace: (() -> Void)?
    /// What the message means here, above it.
    var title: String?
    /// Where in the run it happened, below it, each on one line.
    var notes: [String] = []
    /// Copied with the error, for somebody else to look at.
    var statement: (sql: String, driver: DriverID?, engine: String?)?
    /// What the assistant can be asked about, or a lost connection opened
    /// again.
    var query: FailedQuery?
    @State var showsMore = false

    /// A server can send back a statement of megabytes, which would take
    /// seconds to lay out.
    static let shownLimit = 65_536

    /// What is shown of `message`, and a line that says so when it is cut.
    static func shown(of message: String) -> (text: String, cut: String?) {
        guard message.utf8.count > shownLimit, case let count = message.count, count > shownLimit else { return (message, nil) }
        return (
            message.prefix(shownLimit) + "…",
            L("The first \(shownLimit) of \(count) characters are shown. Copying takes the whole message.")
        )
    }

    /// What is shown, from top to bottom. A copy is made of the same.
    enum Row {
        case title(String), advice(String), message(String), place(ErrorExcerpt), parts([QueryFailure.Part])
        case more([QueryFailure.Part]), note(String)

        var text: String {
            switch self {
            case .title(let text), .advice(let text), .message(let text), .note(let text): text
            case .place(let excerpt): excerpt.text
            case .parts(let parts), .more(let parts): parts.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
            }
        }
    }

    var rows: [Row] {
        var rows: [Row] = []
        if let title { rows.append(.title(title)) }
        if let advice = failure.advice { rows.append(.advice(advice)) }
        rows.append(.message(failure.message))
        if let place { rows.append(.place(place)) }
        if !failure.parts.isEmpty { rows.append(.parts(failure.parts)) }
        if !failure.moreParts.isEmpty { rows.append(.more(failure.moreParts)) }
        for note in notes { rows.append(.note(note)) }
        return rows
    }

    func text(withMore: Bool) -> String {
        rows.filter { if case .more = $0 { withMore } else { true } }.map(\.text).joined(separator: "\n")
    }

    /// Every part, with the statement and its engine.
    var textWithStatement: String? {
        guard let statement else { return nil }
        let sql = SQLSecretRedactor.redact(statement.sql, driver: statement.driver)
        return [statement.engine, sql, text(withMore: true)].compactMap(\.self).joined(separator: "\n\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            message
            // Outside what scrolls, so that a long message does not hide it.
            if let query { ErrorActionsBar(query: query).id(query.id) }
        }
    }

    private var message: some View {
        ScrollView {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .accessibilityLabel(failure.name)
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    let shown = rows
                    ForEach(shown.indices, id: \.self) { view(of: shown[$0]) }
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                CopyButton(text: text(withMore: showsMore), help: L("Copy error"), title: L("Copy"))
                    .accessibilityLabel(L("Copy error"))
                if statement != nil {
                    Menu { copyCommands } label: { Image(systemName: "ellipsis.circle").font(.system(size: 11)) }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(L("Copy options"))
                        .accessibilityLabel(L("Copy options"))
                }
            }
            .padding(BerryTheme.Space.md)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .contextMenu { copyCommands }
    }

    @ViewBuilder
    private func view(of row: Row) -> some View {
        switch row {
        case .title(let title): Text(verbatim: title).font(.headline)
        case .advice(let advice): Text(verbatim: advice)
        case .message(let message):
            let shown = Self.shown(of: message)
            Text(verbatim: shown.text).foregroundStyle(failure.isConnectionLost ? .secondary : .primary)
            if let cut = shown.cut { Text(verbatim: cut).foregroundStyle(.secondary) }
            if place == nil, let goToPlace {
                Button(L("Go to Statement"), action: goToPlace).buttonStyle(.link).help(L("Move the cursor there"))
            }
        case .place(let excerpt): ErrorExcerptView(excerpt: excerpt, goToPlace: goToPlace)
        case .parts(let parts): grid(of: parts)
        case .more(let parts):
            DisclosureGroup(L("More"), isExpanded: $showsMore) {
                grid(of: parts).frame(maxWidth: .infinity, alignment: .leading)
            }
        case .note(let note): Text(verbatim: note).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder
    private var copyCommands: some View {
        Button(L("Copy Error")) { GridCopy.write(text(withMore: showsMore), formulaProtected: false) }
        if rows.count > 1 {
            Button(L("Copy Message")) { GridCopy.write(failure.message, formulaProtected: false) }
        }
        if let textWithStatement {
            Button(L("Copy Error and Statement")) { GridCopy.write(textWithStatement, formulaProtected: false) }
        }
    }

    private func grid(of parts: [QueryFailure.Part]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.md, verticalSpacing: BerryTheme.Space.xs) {
            ForEach(parts, id: \.label) { part in
                GridRow {
                    Text(verbatim: part.label)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    let shown = Self.shown(of: part.value)
                    VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                        Text(verbatim: shown.text)
                            .accessibilityLabel(Text(verbatim: "\(part.label): \(shown.text)"))
                        if let cut = shown.cut { Text(verbatim: cut).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }
}

extension QueryErrorView {
    init(message: String) { self.init(failure: QueryFailure(message: message)) }
}

extension QueryFailure {
    typealias Part = (label: String, value: String)

    /// What the tab and VoiceOver call it.
    var name: String { isConnectionLost ? L("Connection lost") : L("Error") }

    /// Comes before a message only somebody technical can read.
    var advice: String? {
        if isConnectionLost { return L("The connection to the server was lost. Connect again to go on.") }
        guard fields?.needsTextCast == true else { return nil }
        return L("BerryDB cannot read a column of this type yet. List the columns instead of using *, and cast this one to text, for example relacl::text[].")
    }

    /// What the server sent besides the message, in the order it helps.
    var parts: [Part] {
        let table = [fields?.schema, fields?.table].compactMap(\.self).joined(separator: ".")
        return Self.filled([
            (L("Detail"), fields?.detail), (L("Hint"), fields?.hint), (L("Table"), fields?.table == nil ? nil : table),
            (L("Column"), fields?.column), (L("Constraint"), fields?.constraint), (L("Data Type"), fields?.dataType),
            (L("Procedure"), fields?.procedure.map { name in fields?.procedureLine.map { L("\(name), line \(String($0))") } ?? name }),
            (L("Code"), code),
        ])
    }

    /// For somebody who looks into a function of the server.
    var moreParts: [Part] {
        Self.filled([
            (L("Context"), fields?.context), (L("Internal Query"), fields?.internalQuery), ("SQLSTATE", fields?.sqlState),
            (L("Severity"), fields?.severity.map(String.init)), (L("State"), fields?.state.map(String.init)),
        ])
    }

    private static func filled(_ parts: [(String, String?)]) -> [Part] {
        parts.compactMap { label, value in value.map { (label, $0) } }
    }
}
