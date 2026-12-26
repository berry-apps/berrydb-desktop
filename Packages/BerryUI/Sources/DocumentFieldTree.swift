import AppKit
import BerryDataSourceKit
import SwiftUI

/// The fields of a document as a tree. Return or a double-click edits a value
/// or opens an object, Delete removes a field, Command-C copies its value, and
/// the left and right arrows close and open.
struct DocumentFieldTree: View {
    @Bindable var editor: DocumentEditor
    @FocusState private var isListFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if editor.canWrite {
                toolbar
                Divider()
            }
            columnTitles
            Divider()
            list
            if let value = editor.openValue {
                Divider()
                DocumentValueText(editor: editor, value: value)
            }
        }
        .onAppear { isListFocused = true }
        .onChange(of: editor.openValue == nil) { _, isClosed in if isClosed { isListFocused = true } }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: BerryTheme.Space.xs) {
            Menu {
                ForEach(DocumentValueType.choices(for: editor.kind), id: \.self) { type in
                    Button { editor.add(type) } label: { Text(verbatim: type.title(for: editor.kind)) }
                }
            } label: {
                Label(L("Add Field"), systemImage: "plus")
            }
            .help(L("Adds a field to the chosen object, or beside the chosen value."))
            Button {
                if let path = editor.selection { editor.remove(path) }
            } label: {
                Label(L("Remove Field"), systemImage: "minus")
            }
            .disabled(!canChange)
            // The menu of the row, for those who do not use a second button.
            Menu {
                if let path = editor.selection { menu(path) }
            } label: {
                Label(L("More"), systemImage: "ellipsis.circle")
            }
            .disabled(editor.selection == nil)
            Spacer()
            Button { editor.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(editor.undoName == nil)
                .iconName(editor.undoName.map { L("Undo \($0)") } ?? L("Undo"))
            Button { editor.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(editor.redoName == nil)
                .iconName(editor.redoName.map { L("Redo \($0)") } ?? L("Redo"))
        }
        .menuStyle(.button)
        .buttonStyle(IconButtonStyle(showsLabel: true))
        .labelStyle(IconOrTitledLabelStyle(showsTitle: true))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, BerryTheme.Space.sm)
        .padding(.vertical, 3)
        .disabled(editor.openValue != nil)
    }

    private var canChange: Bool {
        guard let path = editor.selection else { return false }
        return editor.canChange(path)
    }

    /// A type is offered when the value says the same in it. Null can become
    /// any type, and any value null.
    private func typeChoices(_ path: [Int]) -> some View {
        let current = editor.type(at: path)
        return Section(L("Types This Value Fits")) {
            ForEach(editor.types(at: path)) { choice in
                Toggle(isOn: Binding { choice.id == current } set: { _ in editor.setType(choice.id, at: path) }) {
                    Text(verbatim: choice.id.title(for: editor.kind))
                }
                .disabled(!choice.isPossible)
            }
        }
    }

    // MARK: List

    private var columnTitles: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            Text(L("Name")).frame(width: DocumentFieldRow.nameWidth, alignment: .leading)
            Text(L("Value")).frame(maxWidth: .infinity, alignment: .leading)
            Text(L("Type")).frame(width: DocumentFieldRow.typeWidth, alignment: .leading)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 3)
        .accessibilityHidden(true)
    }

    private var list: some View {
        ScrollViewReader { scroller in
            List(selection: $editor.selection) {
                ForEach(editor.rows) { row in
                    DocumentFieldRow(row: row, input: input(of: row), toggle: { editor.toggle(row.id) }) { end in
                        editor.inputEnded(end)
                        if end != .left { isListFocused = true }
                    }
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .alternatingRowBackgrounds()
            .environment(\.defaultMinListRowHeight, 20)
            .focused($isListFocused)
            .contextMenu(forSelectionType: [Int].self) { chosen in
                if let path = chosen.first { menu(path) }
            } primaryAction: { chosen in
                if let path = chosen.first { activate(path) }
            }
            .onDeleteCommand { if let path = editor.selection { editor.remove(path) } }
            .onCopyCommand {
                guard let path = editor.selection, let value = editor.document.value(at: path) else { return [] }
                return [NSItemProvider(object: text(of: value) as NSString)]
            }
            .onKeyPress(.return) {
                guard let path = editor.selection else { return .ignored }
                activate(path)
                return .handled
            }
            .onKeyPress(.leftArrow) { editor.move(into: false) ? .handled : .ignored }
            .onKeyPress(.rightArrow) { editor.move(into: true) ? .handled : .ignored }
            .onChange(of: editor.selection) { _, path in if let path { scroller.scrollTo(path) } }
            // An input opens at its row, which has to be on the screen.
            .onChange(of: editor.input?.path) { _, path in if let path { scroller.scrollTo(path) } }
            .disabled(editor.openValue != nil)
            .accessibilityLabel(L("Fields of the document"))
        }
    }

    private func input(of row: DocumentEditor.Row) -> DocumentEditor.RowInput? {
        guard let input = editor.input, input.path == row.id else { return nil }
        return input
    }

    private func activate(_ path: [Int]) {
        guard let row = editor.rows.first(where: { $0.id == path }) else { return }
        if case .more = row.content { editor.showMore(below: row) } else { editor.open(path) }
    }

    @ViewBuilder
    private func menu(_ path: [Int]) -> some View {
        if let value = editor.document.value(at: path) {
            let isWritable = editor.canChange(path)
            Button(isWritable ? L("Edit as Text…") : L("Show as Text…")) { editor.openAsText(path) }
            if editor.canWrite {
                Button(L("Rename…")) { editor.askForName(path) }.disabled(!editor.canRename(path))
                Menu(L("Change Type")) { typeChoices(path) }.disabled(!isWritable)
                Button(L("Remove Field")) { editor.remove(path) }.disabled(!isWritable)
            }
            Divider()
            Button(L("Copy Value")) { copy(text(of: value)) }
            Button(L("Copy Name")) { copy(editor.name(at: path)) }
        }
    }

    private func text(of value: BerryDocument) -> String {
        switch value {
        case .object, .array: DocumentCellViewerSheet.text(of: value, kind: editor.kind)
        default: DocumentValueType.text(of: value)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// One field: its name, the start of its value and its type.
struct DocumentFieldRow: View {
    static let nameWidth: CGFloat = 230
    static let typeWidth: CGFloat = 90

    let row: DocumentEditor.Row
    /// What is being entered for this row.
    let input: DocumentEditor.RowInput?
    let toggle: () -> Void
    let inputEnded: (CellInputPopover.End) -> Void

    var body: some View {
        switch row.content {
        case .more(let count):
            Text(L("\(count) more, press Return to show some"))
                .italic()
                .foregroundStyle(.secondary)
                .padding(.leading, indent + 16)
        case .value(let text, let type):
            HStack(spacing: BerryTheme.Space.sm) {
                name.frame(width: Self.nameWidth, alignment: .leading).background { anchor(for: .name) }
                Text(verbatim: text)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(row.isOpen == nil ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background { anchor(for: .value) }
                Text(verbatim: type)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: Self.typeWidth, alignment: .leading)
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "\(row.name), \(type)"))
            .accessibilityValue(spokenValue(text))
            .accessibilityHint(row.lock ?? "")
            .accessibilityActions {
                if row.isOpen != nil { Button(toggleName, action: toggle) }
            }
        }
    }

    /// A deep field still has room for its name.
    private var indent: CGFloat { CGFloat(min(row.id.count - 1, 10)) * 14 }

    private var name: some View {
        HStack(spacing: 3) {
            if row.isOpen == nil {
                Color.clear.frame(width: 14, height: 1)
            } else {
                Button(action: toggle) {
                    Image(systemName: row.isOpen == true ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .iconName(toggleName)
            }
            Text(verbatim: row.name)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(Text(verbatim: row.name))
            if let lock = row.lock {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .iconName(lock)
            }
        }
        .padding(.leading, indent)
    }

    private var toggleName: String { row.isOpen == true ? L("Collapse") : L("Expand") }

    private func spokenValue(_ text: String) -> String {
        guard let isOpen = row.isOpen else { return text }
        return text + ", " + (isOpen ? L("expanded") : L("collapsed"))
    }

    @ViewBuilder
    private func anchor(for part: DocumentEditor.RowInput.Part) -> some View {
        if let input, input.part == part { InputAnchor(model: input.model, onEnd: inputEnded) }
    }
}

/// Where the input of a row opens. It is the one of the grid, whose keys
/// belong to its popover.
private struct InputAnchor: NSViewRepresentable {
    let model: CellInputModel
    let onEnd: (CellInputPopover.End) -> Void

    final class Coordinator {
        var shown: CellInputModel?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard context.coordinator.shown !== model else { return }
        context.coordinator.shown = model
        // The view gets its window and its place after this update.
        DispatchQueue.main.async { [weak view] in
            // Without a place for the input an added field stays under the
            // name it has. Taken away again, it would seem that nothing
            // happened.
            guard let view, view.window != nil else {
                onEnd(.left)
                return
            }
            CellInputPopover(model, onEnd: onEnd).show(at: view.bounds, of: view)
        }
    }
}

/// One whole value below the tree, for those a row cannot hold.
private struct DocumentValueText: View {
    let editor: DocumentEditor
    let value: DocumentEditor.OpenValue
    @State private var takesFocus = true

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            HStack {
                Text(verbatim: value.name).font(.system(.callout, design: .monospaced).weight(.semibold)).lineLimit(1)
                Text(verbatim: value.type).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            textView
                .frame(height: 170)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.15), lineWidth: 1))
            if let problem = value.problem {
                Label { Text(verbatim: problem.message) } icon: { StatusSymbol(mark: .failed) }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if value.isReadOnly {
                    Button(L("Done")) { editor.closeValue() }.keyboardShortcut(.cancelAction)
                } else {
                    Button(L("Cancel")) { editor.closeValue() }.keyboardShortcut(.cancelAction)
                    Button(L("OK")) { editor.takeValue() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!value.hasChanges)
                }
            }
        }
        .padding(BerryTheme.Space.md)
        .onChange(of: value.problem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem.message).post() }
        }
    }

    private var text: Binding<String> {
        Binding { editor.openValue?.text ?? "" } set: { editor.openValue?.text = $0 }
    }

    @ViewBuilder
    private var textView: some View {
        if value.isJSON {
            MongoShellTextView(
                text: text, onCursorMove: { _ in }, onRun: { editor.takeValue() }, pendingFocus: takesFocus,
                onDidFocus: { takesFocus = false }, showsLineNumbers: true, errorMark: value.problem?.mark,
                goToErrorRequestID: editor.refusals, isEditable: !value.isReadOnly
            )
        } else {
            SQLEditorTextView(
                text: text, onCursorMove: { _ in }, onRunCurrent: { _ in editor.takeValue() }, onRunAll: { editor.takeValue() },
                pendingFocus: takesFocus, onDidFocus: { takesFocus = false }, highlight: { _ in }, showsLineNumbers: false,
                isEditable: !value.isReadOnly
            )
        }
    }
}
