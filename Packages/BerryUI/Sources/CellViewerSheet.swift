import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// Cell viewer/editor: large text, JSON, hex, and image tabs.
/// Editing (when allowed) stages through the same ChangeSet path as inline
/// edits, so the review shows the statement before it runs.
struct CellViewerSheet: View {
    enum Tab: Hashable {
        case text
        case json
        case hex
        case image
    }

    let value: BerryValue
    let columnName: String
    /// Whether the column's type is JSON, which a NULL does not tell.
    var isJSONColumn = false
    /// Whether the server stores a JSON document in a form of its own.
    var isJSONStoredAnew = false
    /// Stages the text and returns why it was refused; nil when the cell can
    /// only be looked at.
    let onSave: ((String) -> String?)?

    @Environment(\.dismiss) private var dismiss
    @State private var tabs: [Tab] = []
    @State private var tab: Tab = .text
    @State private var text = ""
    @State private var json = JSONCellText()
    @State private var savesCompact = false
    @State private var formatRequestID = 0
    @State private var goesToProblem = false
    @State private var asksToDiscard = false
    @State private var refusal: String?
    /// Read when the Image tab is opened first.
    @State private var picture: CellPicture?

    /// The text of a shortened value or of one that is only named is not the
    /// value.
    private var isEditable: Bool { onSave != nil && !value.isShownShortened }
    private var original: String { value.displayString ?? "" }

    /// The tabs for the value, the one that opens first in front. A long JSON
    /// text is often a single line, which takes seconds to lay out in the
    /// Text tab.
    static func tabs(for value: BerryValue, isJSONColumn: Bool) async -> (tabs: [Tab], first: Tab) {
        switch value {
        case .bytes(let data):
            let isPicture = await Task.detached { CellPicture.header(of: data) != nil }.value
            return (isPicture ? [.hex, .image] : [.hex], .hex)
        case .json:
            return ([.text, .json], .json)
        case .text(let text) where !isJSONColumn:
            let start = text.first { !$0.isWhitespace }
            guard start == "{" || start == "[" else { return ([.text], .text) }
            let isJSON = await Task.detached { JSONText.problem(in: text) == nil }.value
            guard isJSON else { return ([.text], .text) }
            return ([.text, .json], JSONSyntaxHighlighter.isTooLong(text) ? .json : .text)
        default:
            return isJSONColumn ? ([.text, .json], .json) : ([.text], .text)
        }
    }

    /// A document stored in one line stays in one, or a change of one word
    /// would change every line and could make it too long for its column.
    static func startsCompact(_ stored: String) -> Bool { !stored.isEmpty && !stored.contains(where: \.isNewline) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(columnName)
                    .font(.headline)
                Spacer()
                if tabs.count > 1 {
                    Picker("", selection: Binding { tab } set: { select($0) }) {
                        ForEach(tabs, id: \.self) { tab in
                            Text(title(for: tab)).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: CGFloat(tabs.count) * 90)
                }
            }
            .padding(10)
            Divider()

            Group {
                if tabs.isEmpty { ProgressView() } else { content }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footer.padding(10)
        }
        .frame(width: 680, height: 480)
        .task {
            text = original
            savesCompact = Self.startsCompact(original)
            let found = await Self.tabs(for: value, isJSONColumn: isJSONColumn)
            tab = found.first
            tabs = found.tabs
            if tab == .json { await json.open(text) }
        }
        .onChange(of: value) { picture = nil }
        .interactiveDismissDisabled(isEditable)
        .confirmationDialog(L("Discard what was typed for this value?"), isPresented: $asksToDiscard) {
            Button(L("Discard"), role: .destructive) { dismiss() }
            Button(L("Cancel"), role: .cancel) {}
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if tab == .json, json.isOpen { validity }
            if let refusal {
                Label { Text(verbatim: refusal) } icon: { StatusSymbol(mark: .failed) }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if case .bytes(let data) = value {
                    Text(verbatim: ByteCountFormatter.string(
                        fromByteCount: Int64(data.count), countStyle: .binary
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                if tab == .json, isEditable {
                    Button(L("Format")) { formatRequestID += 1 }
                        .disabled(!json.isValid)
                    if !isJSONStoredAnew {
                        Toggle(L("Stage as one line"), isOn: $savesCompact)
                            .help(L("Leaves out the line breaks and the indentation. Numbers, keys and their order stay as they are."))
                    }
                }
                Spacer()
                Button(L("Close"), action: close)
                    .keyboardShortcut(.cancelAction)
                if isEditable {
                    Button(L("Stage Change"), action: stage)
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(tab == .json && !json.isValid)
                }
            }
        }
    }

    private var validity: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if json.text.isEmpty {
                Text(L("Type a JSON document to set a value")).foregroundStyle(.secondary)
            } else if let problem = json.problem {
                StatusSymbol(mark: .failed)
                Text(verbatim: problem.message)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L("Show")) { goesToProblem = true }
                    .buttonStyle(.link)
            } else if json.isChecked {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(L("Valid JSON")).foregroundStyle(.secondary)
            } else {
                Text(L("Checking…")).foregroundStyle(.secondary)
            }
            Spacer()
            if !json.isColored {
                Text(L("Shown without colors because of its size")).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .text:
            if isEditable {
                // Not a `TextEditor`: that one follows the system setting for
                // smart quotes, which changes what is typed.
                editor($text, highlight: JSONSyntaxHighlighter.plain)
            } else {
                scrollableMonospaced(text)
            }
        case .json:
            if json.isOpen {
                editor(Bindable(json).text, highlight: JSONSyntaxHighlighter.highlight, isJSON: true)
            } else {
                ProgressView()
            }
        case .hex:
            if case .bytes(let data) = value {
                scrollableMonospaced(HexDump.format(data))
            }
        case .image:
            if case .bytes(let data) = value { preview(of: data) }
        }
    }

    @ViewBuilder
    private func preview(of data: Data) -> some View {
        switch picture {
        case .picture(let image):
            Image(image, scale: 1, label: Text(L("Image")))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .padding(12)
        case .tooLarge(let header):
            note(L("This picture is too large to be shown here."), header)
        case .damaged(let header):
            note(L("This picture cannot be decoded."), header)
        case nil:
            ProgressView().task(id: data) {
                let read = await Task.detached { CellPicture.read(data) }.value
                if !Task.isCancelled { picture = read }
            }
        }
    }

    private func note(_ text: String, _ header: CellPicture.Header) -> some View {
        VStack(spacing: 4) {
            Text(text)
            Text(verbatim: header.format + ", " + L("\(header.width.formatted()) × \(header.height.formatted()) pixels"))
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .textSelection(.enabled)
        .padding(12)
    }

    private func editor(
        _ text: Binding<String>, highlight: @escaping @MainActor (NSTextStorage) -> Void, isJSON: Bool = false
    ) -> some View {
        SQLEditorTextView(
            text: text, onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {},
            formatRequestID: isJSON ? formatRequestID : 0,
            pendingFocus: isJSON && goesToProblem,
            pendingSelection: json.problem.map { NSRange(location: $0.offset, length: 0) },
            onDidFocus: { goesToProblem = false },
            highlight: highlight, showsLineNumbers: isJSON, isEditable: isEditable,
            layOut: { JSONText.laidOut($0, .indented) }
        )
    }

    /// What was typed in one tab goes on in the other.
    private func select(_ next: Tab) {
        if tab == .json, json.isOpen { text = json.value }
        tab = next
        if next == .json { Task { await json.open(text) } }
    }

    private var typed: String { tab == .json && json.isOpen ? json.value : text }

    private func close() {
        if isEditable, typed != original { asksToDiscard = true } else { dismiss() }
    }

    private func stage() {
        guard tab == .json else { return finish(text) }
        Task {
            guard let staged = await json.staged(compact: savesCompact && !isJSONStoredAnew) else { return }
            finish(staged)
        }
    }

    /// The text the cell holds already is no change. An empty text for a NULL
    /// is one. What was refused stays here to be corrected or copied.
    private func finish(_ staged: String) {
        refusal = nil
        if staged != original || (value.isNull && tab == .text) { refusal = onSave?(staged) }
        if refusal == nil { dismiss() }
    }

    private func scrollableMonospaced(_ content: String) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(content)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
    }

    private func title(for tab: Tab) -> String {
        switch tab {
        case .text: L("Text")
        case .json: L("JSON")
        case .hex: L("Hex")
        case .image: L("Image")
        }
    }
}
