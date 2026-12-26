import AppKit
import BerryDataSourceKit
import SwiftUI

/// What a save will change, field by field, and the request that does it.
struct DocumentReviewView: View {
    let review: DocumentEditor.Review
    @State private var showsWholeCommand = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if review.edit.isReordered {
                    Label(
                        L("The order of the fields changes, or a name is there twice. The whole document is written, and only if nobody else changed any of it."),
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(BerryTheme.Space.md)
                    Divider()
                }
                ForEach(review.lines.indices, id: \.self) { index in
                    DocumentReviewLine(line: review.lines[index])
                    Divider()
                }
                command
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var command: some View {
        let shown = ReviewedStatementText(review.command, showsAll: showsWholeCommand)
        return VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            HStack {
                Text(L("What will be sent")).font(.headline)
                Spacer()
                Button(L("Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(review.command, forType: .string)
                }
                .accessibilityHint(L("Copies the whole request."))
            }
            Text(verbatim: shown.text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if shown.isShortened {
                Button(L("Show the whole statement")) { showsWholeCommand = true }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(BerryTheme.Space.md)
    }
}

/// One field that is added, removed or changed. The word says it as well as
/// the symbol and its color.
private struct DocumentReviewLine: View {
    let line: DocumentEditor.ReviewLine

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
            Label(word, systemImage: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 90, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: line.name)
                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled)
                if let old = line.old { value(old, title: L("Old")) }
                if let new = line.new { value(new, title: L("New")) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func value(_ value: DocumentEditor.ReviewLine.Value, title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
            Text(verbatim: title).font(.caption).foregroundStyle(.secondary).frame(width: 32, alignment: .leading)
            Text(verbatim: value.text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(3)
            Text(verbatim: value.type).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var word: String {
        switch line.kind {
        case .added: L("Added")
        case .removed: L("Removed")
        case .changed: L("Changed")
        }
    }

    private var symbol: String {
        switch line.kind {
        case .added: "plus.circle"
        case .removed: "minus.circle"
        case .changed: "pencil.circle"
        }
    }

    private var color: Color {
        switch line.kind {
        case .added: .green
        case .removed: .red
        case .changed: .secondary
        }
    }
}

/// The three versions of a document that somebody else changed meanwhile.
struct DocumentConflictView: View {
    let conflict: DocumentEditor.Conflict

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(
                L("Someone else changed this document after you opened it, so nothing was saved."),
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .padding(BerryTheme.Space.md)
            Divider()
            columns(L("Field"), L("When you opened it"), L("On the server now"), L("Your version"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(conflict.fields.indices, id: \.self) { index in
                        row(conflict.fields[index])
                        Divider()
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    private func row(_ field: DocumentEditor.Conflict.Field) -> some View {
        let opened = text(field.opened), theirs = text(field.theirs), mine = text(field.mine)
        return columns(field.name, opened, theirs, mine)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: field.name))
            .accessibilityValue(L("When you opened it: \(opened). On the server now: \(theirs). Your version: \(mine)."))
    }

    private func text(_ value: BerryDocument?) -> String { value.map { DocumentEditor.line($0) } ?? L("No field") }

    private func columns(_ first: String, _ second: String, _ third: String, _ fourth: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
            column(first)
            column(second)
            column(third)
            column(fourth)
        }
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.vertical, 6)
    }

    private func column(_ text: String) -> some View {
        Text(verbatim: text).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
    }
}
