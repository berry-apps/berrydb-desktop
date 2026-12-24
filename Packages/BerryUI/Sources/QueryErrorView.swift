import BerryCore
import BerryDriverKit
import SwiftUI

/// Why a statement failed, in the words of the server or the app, first and
/// ready to be read or copied. Shared by every query tab and the plans.
struct QueryErrorView: View {
    let failure: QueryFailure
    /// The line it happened on.
    var place: ErrorExcerpt?
    /// What the message means here, above it.
    var title: String?
    /// Where in the run it happened, below it, each on one line.
    var notes: [String] = []
    /// The error together with its statement, for somebody else to look at.
    var textWithStatement: (() -> String)?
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

    var body: some View {
        let shown = Self.shown(of: failure.message)
        ScrollView {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .accessibilityLabel(failure.name)
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    if let title { Text(verbatim: title).font(.headline) }
                    if let advice = failure.advice { Text(verbatim: advice) }
                    Text(verbatim: shown.text).foregroundStyle(failure.isConnectionLost ? .secondary : .primary)
                    if let cut = shown.cut { Text(verbatim: cut).foregroundStyle(.secondary) }
                    if let place { ErrorExcerptView(excerpt: place) }
                    rows(failure.parts)
                    if !failure.moreParts.isEmpty {
                        DisclosureGroup(L("More"), isExpanded: $showsMore) {
                            rows(failure.moreParts).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    ForEach(notes, id: \.self) {
                        Text(verbatim: $0).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                CopyButton(text: errorText, help: L("Copy error"), title: L("Copy"))
                    .accessibilityLabel(L("Copy error"))
                if textWithStatement != nil {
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

    private var errorText: String { failure.text(place: place, withMore: showsMore) }

    @ViewBuilder
    private var copyCommands: some View {
        Button(L("Copy Error")) { GridCopy.write(errorText, formulaProtected: false) }
        if place != nil || !failure.parts.isEmpty {
            Button(L("Copy Message")) { GridCopy.write(failure.message, formulaProtected: false) }
        }
        if let textWithStatement {
            Button(L("Copy Error and Statement")) { GridCopy.write(textWithStatement(), formulaProtected: false) }
        }
    }

    @ViewBuilder
    private func rows(_ parts: [QueryFailure.Part]) -> some View {
        if !parts.isEmpty {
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
        isConnectionLost ? L("The connection to the server was lost. Connect again to go on.") : nil
    }

    /// What the server sent besides the message, in the order it helps.
    var parts: [Part] {
        let table = [fields?.schema, fields?.table].compactMap(\.self).joined(separator: ".")
        return Self.filled([
            (L("Detail"), fields?.detail), (L("Hint"), fields?.hint), (L("Table"), fields?.table == nil ? nil : table),
            (L("Column"), fields?.column), (L("Constraint"), fields?.constraint), (L("Data Type"), fields?.dataType),
            (L("Procedure"), fields?.procedure.map { name in fields?.procedureLine.map { L("\(name), line \($0)") } ?? name }),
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

    func text(place: ErrorExcerpt? = nil, withMore: Bool) -> String {
        ([advice, message, place?.text].compactMap(\.self) + (parts + (withMore ? moreParts : [])).map { "\($0.label): \($0.value)" })
            .joined(separator: "\n")
    }

    /// Every part, with the statement and its engine, for somebody else.
    func text(place: ErrorExcerpt? = nil, withStatement sql: String, driver: DriverID?, engine: String?) -> String {
        [
            engine, SQLSecretRedactor.redact(sql, driver: driver), text(place: place, withMore: true),
        ].compactMap(\.self).joined(separator: "\n\n")
    }
}
