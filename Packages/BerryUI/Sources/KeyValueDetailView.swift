import BerryCore
import BerryKeyValueKit
import SwiftUI

/// One key and its value, shown by the type the server gives it. Each edit is
/// one command, which is shown before it runs.
struct KeyValueDetailView: View {
    let model: KeyValueDetailModel
    let canWrite: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            notices
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { if model.state == .loading { await model.load() } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            HStack(spacing: BerryTheme.Space.sm) {
                Text(model.key.rowText)
                    .font(.system(.body, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(model.key.rowText)
                if model.type != .none { KeyValueTypeBadge(type: model.type) }
                Spacer(minLength: 0)
                Button { Task { await model.load() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help(L("Read the value again"))
                    .accessibilityLabel(L("Read the value again"))
                    .disabled(model.isBusy || model.isDirty)
            }
            if model.state == .shown { KeyValueExpiryButton(model: model, canWrite: canWrite) }
        }
        .padding(10)
    }

    @ViewBuilder
    private var notices: some View {
        if let message = model.message {
            KeyValueNotice(text: message)
        }
        if let conflict = model.conflict {
            VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                Text(L("On the server now:")).font(.caption.bold())
                ScrollView {
                    Text(verbatim: conflict.quoted(upTo: 10_000))
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
                .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack { conflictButtons(conflict) }
                    VStack(alignment: .leading) { conflictButtons(conflict) }
                }
                .buttonStyle(.compact)
            }
            .padding(10)
            Divider()
        }
        if let typed = model.orphanedText {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                Text(L("What you typed is not saved.")).font(.caption)
                HStack {
                    Button(L("Copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(typed, forType: .string)
                    }
                    Button(L("Discard")) { Task { await model.discardTyped() } }
                }
            }
            .buttonStyle(.compact)
            .padding(10)
            Divider()
        }
    }

    @ViewBuilder
    private func conflictButtons(_ conflict: KeyValueBytes) -> some View {
        Button(L("Use the server's value")) { Task { await model.resolveConflict(keepingTyped: false) } }
        Button(L("Keep what I typed")) { Task { await model.resolveConflict(keepingTyped: true) } }
            .disabled(!conflict.isText)
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .loading:
            ProgressView()
        case .failed(let reason):
            ContentUnavailableView(L("The value could not be read"), systemImage: "xmark.octagon", description: Text(reason))
        case .missing:
            ContentUnavailableView(L("The key does not exist"), systemImage: "questionmark.circle")
        case .expired:
            ContentUnavailableView(L("The key has expired"), systemImage: "clock.badge.xmark")
        case .timeUp:
            ContentUnavailableView {
                Label(L("The time of the key is up"), systemImage: "clock.badge.questionmark")
            } description: {
                Text(L("The server has not said whether the key is gone. Somebody can have given it more time."))
            } actions: {
                Button(L("Try Again")) { Task { await model.readTimeLeft() } }
            }
        case .shown:
            switch model.type {
            case .string:
                KeyValueStringView(model: model, canWrite: canWrite)
            case .other(let name):
                ContentUnavailableView(
                    L("This value cannot be shown"), systemImage: "puzzlepiece.extension",
                    description: Text(L("It has the type \(name), which a module of the server adds. The commands of the module read it in the console."))
                )
            default:
                KeyValueMembersView(model: model, canWrite: canWrite)
            }
        }
    }
}

struct KeyValueNotice: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption).foregroundStyle(.red)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        Divider()
    }
}

// MARK: - A string

private struct KeyValueStringView: View {
    @Bindable var model: KeyValueDetailModel
    let canWrite: Bool

    var body: some View {
        VStack(spacing: 0) {
            if model.string?.isText == false {
                fixedText(HexDump.format(model.string?.data ?? Data()))
            } else if model.isEditable {
                // One that may only be read is the same view: a text of
                // megabytes stops the window in any other. It takes over
                // whether it can be changed when it is made.
                editor.id(canWrite)
            } else {
                fixedText(model.string?.text ?? "")
            }
            Divider()
            footer
        }
    }

    @ViewBuilder
    private var editor: some View {
        if model.form == .json {
            SQLEditorTextView(
                text: Bindable(model.json).text, documentID: model.id, onCursorMove: { _ in },
                onRunCurrent: { _ in }, onRunAll: {}, highlight: { JSONSyntaxHighlighter.highlight($0) },
                isEditable: canWrite
            )
        } else {
            SQLEditorTextView(
                text: $model.text, documentID: model.id, onCursorMove: { _ in },
                onRunCurrent: { _ in }, onRunAll: {}, highlight: { JSONSyntaxHighlighter.plain($0) },
                isEditable: canWrite
            )
        }
    }

    private func fixedText(_ text: String) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: text)
                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                .fixedSize()
                .padding(10)
        }
        .defaultScrollAnchor(.topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            if let change = model.savingChange { KeyValueCommandText(change: change) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: BerryTheme.Space.sm) {
                    formPicker
                    status
                    Spacer(minLength: 0)
                    saveButtons
                }
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    HStack(spacing: BerryTheme.Space.sm) { formPicker }
                    HStack(spacing: BerryTheme.Space.sm) {
                        status
                        Spacer(minLength: 0)
                        saveButtons
                    }
                }
            }
        }
        .padding(BerryTheme.Space.sm)
    }

    @ViewBuilder
    private var formPicker: some View {
        if model.isJSON, model.isEditable {
            Picker(L("Show as"), selection: Binding(
                get: { model.form }, set: { form in Task { await model.select(form) } }
            )) {
                Text(L("JSON")).tag(KeyValueDetailModel.Form.json)
                Text(L("Text")).tag(KeyValueDetailModel.Form.text)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if model.form == .json, canWrite {
                Button(L("One Line")) { Task { await model.makeOneLine() } }
                    .buttonStyle(.compact)
                    .help(L("Takes out the line breaks and the indentation. What stands in the editor is what is saved."))
                    .disabled(!model.json.isValid)
            }
        }
    }

    @ViewBuilder
    private var saveButtons: some View {
        // Also when the connection became read-only after the typing.
        if model.savingChange != nil {
            HStack(spacing: BerryTheme.Space.sm) {
                Button(L("Revert")) { Task { await model.revert() } }
                    .buttonStyle(.compact)
                    .disabled(model.isBusy || model.conflict != nil)
                KeyValueWriteButton(L("Save")) { await model.save() }
                    .buttonStyle(.compactRun)
                    .keyboardShortcut("s")
                    .disabled(!model.canSave)
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var status: some View {
        let size = (model.total ?? 0).formatted(.byteCount(style: .memory))
        if model.hasMore {
            if model.isTooLong {
                Text(L("The first part of \(size). A value this long cannot be opened here."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(L("The first part of \(size).")).font(.caption).foregroundStyle(.secondary)
                Button(L("Load All")) { Task { await model.loadMore() } }
                    .buttonStyle(.compact)
                    .disabled(model.isBusy)
            }
        } else if model.string?.isText == false {
            Text(L("\(size), not text, so it cannot be edited here.")).font(.caption).foregroundStyle(.secondary)
        } else if model.form == .json, let problem = model.json.problem {
            Text(problem.message).font(.caption).foregroundStyle(.red).lineLimit(2)
        } else {
            Text(size).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - A collection

private struct KeyValueMembersView: View {
    /// A value of a row, shown whole.
    private struct Viewed: Identifiable {
        let id = UUID()
        let title: String
        let bytes: KeyValueBytes
    }

    let model: KeyValueDetailModel
    let canWrite: Bool

    @State private var viewed: Viewed?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let total = model.total {
                Text(L("\(model.rows.count.formatted()) of \(total.formatted()) loaded"))
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                Divider()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.rows) { row in
                        if let edit = model.edit, edit.name == row.name {
                            KeyValueMemberEditor(model: model)
                        } else {
                            memberRow(row)
                        }
                        Divider()
                    }
                    if isEditingGoneMember { KeyValueMemberEditor(model: model) }
                    if model.hasMore {
                        Button(model.isBusy ? L("Loading…") : L("Load More")) { Task { await model.loadMore() } }
                            .disabled(model.isBusy)
                            .padding(10)
                    }
                }
            }
            if canWrite {
                Divider()
                KeyValueAddBar(model: model)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $viewed) { viewed in
            CellViewerSheet(value: viewed.bytes.viewed, columnName: viewed.title, onSave: nil)
        }
    }

    /// Its row went when the server said that the member is gone, and the
    /// typed text stays.
    private var isEditingGoneMember: Bool { model.edit != nil && model.edit?.stored == nil }

    private func memberRow(_ row: KeyValueDetailModel.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
            if let place = row.place { Text(verbatim: place).foregroundStyle(.secondary) }
            if let name = row.name {
                cell(name, title: model.key.rowText).fontWeight(row.value != nil || row.score != nil ? .semibold : .regular)
            }
            if let value = row.value { cell(value, title: row.name?.rowText ?? row.place ?? "") }
            if let score = row.score {
                Text(verbatim: KeyValueDetailModel.text(of: score)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !row.fields.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(row.fields.enumerated()), id: \.offset) { _, field in
                        cell(field.value, title: field.name.rowText, label: field.name.rowText + ": ")
                    }
                }
            }
            if canWrite, model.type != .stream { rowButtons(row) }
        }
        .font(.system(.body, design: .monospaced))
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    /// The start of a value, and the ways to all of it.
    private func cell(_ bytes: KeyValueBytes, title: String, label: String = "") -> some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
            Text(verbatim: label + bytes.rowText).lineLimit(4).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if bytes.isLongForRow {
                Button { viewed = Viewed(title: title, bytes: bytes) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .buttonStyle(.borderless)
                    .help(L("View Whole Value…"))
                    .accessibilityLabel(L("View Whole Value…"))
            }
        }
        .contextMenu {
            Button(L("Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(bytes.copied, forType: .string)
            }
            Button(L("View Whole Value…")) { viewed = Viewed(title: title, bytes: bytes) }
        }
    }

    private func rowButtons(_ row: KeyValueDetailModel.Row) -> some View {
        HStack(spacing: BerryTheme.Space.xs) {
            if row.score != nil || (row.name != nil && row.value != nil) {
                let isText = row.value?.isText != false
                Button { model.beginEditing(row) } label: { Image(systemName: "pencil") }
                    .help(isText ? L("Edit") : L("The value is not text, so it cannot be edited here."))
                    .accessibilityLabel(L("Edit"))
                    .disabled(!isText || model.edit != nil)
                    .startsWrite()
            }
            KeyValueWriteButton(role: .destructive) { await model.remove(row) } label: { Image(systemName: "trash") }
                .iconName(L("Remove"), spoken: L("Remove \(row.name?.rowText ?? row.place ?? "")"))
        }
        .buttonStyle(.borderless)
        .disabled(model.isBusy)
    }
}

/// The value of a hash field or the score of a sorted set member, edited in
/// its row.
private struct KeyValueMemberEditor: View {
    @Bindable var model: KeyValueDetailModel

    var body: some View {
        if let edit = model.edit {
            VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                Text(verbatim: edit.name.rowText).font(.system(.body, design: .monospaced)).fontWeight(.semibold)
                if case .score = edit.stored {
                    TextField(L("Score"), text: text).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                } else {
                    SQLEditorTextView(
                        text: text, documentID: model.id, onCursorMove: { _ in },
                        onRunCurrent: { _ in }, onRunAll: {}, highlight: { JSONSyntaxHighlighter.plain($0) },
                        showsLineNumbers: false
                    )
                    .frame(height: 110)
                    .overlay(RoundedRectangle(cornerRadius: BerryTheme.Radius.control).stroke(.separator))
                }
                if edit.stored == nil {
                    Text(L("It is not on the server any more.")).font(.caption).foregroundStyle(.secondary)
                }
                if let change = model.memberChange { KeyValueCommandText(change: change) }
                HStack {
                    Button(L("Cancel")) { model.edit = nil }.buttonStyle(.compact)
                    KeyValueWriteButton(L("Save")) { await model.saveMember() }
                        .buttonStyle(.compactRun)
                        .disabled(model.memberChange == nil)
                }
                .disabled(model.isBusy)
            }
            .padding(10)
            .background(Color.secondary.opacity(0.08))
        }
    }

    private var text: Binding<String> {
        Binding(get: { model.edit?.text ?? "" }, set: { model.edit?.text = $0 })
    }
}

/// Adds a member of the kind the key holds.
private struct KeyValueAddBar: View {
    @Bindable var model: KeyValueDetailModel

    @State private var end = ListEnd.tail

    private var change: KeyValueChangeSet? {
        let key = model.key, name = model.addition.name, value = model.addition.value
        let hasName = !name.trimmingCharacters(in: .whitespaces).isEmpty
        switch model.type {
        case .hash where hasName: return .hashFieldSet(key: key, field: KeyValueBytes(name), value: KeyValueBytes(value))
        case .stream where hasName: return .streamAdd(key: key, field: KeyValueBytes(name), value: KeyValueBytes(value))
        case .set where !name.isEmpty: return .setAdd(key: key, member: KeyValueBytes(name))
        case .list where !value.isEmpty: return .listPush(key: key, value: KeyValueBytes(value), end: end)
        case .sortedSet where hasName:
            return KeyValueDetailModel.score(value).map { .sortedSetAdd(key: key, member: KeyValueBytes(name), score: $0) }
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            HStack {
                switch model.type {
                case .hash, .stream:
                    TextField(L("Field"), text: $model.addition.name)
                    TextField(L("Value"), text: $model.addition.value)
                case .set:
                    TextField(L("Member"), text: $model.addition.name)
                case .sortedSet:
                    TextField(L("Member"), text: $model.addition.name)
                    TextField(L("Score"), text: $model.addition.value)
                default:
                    TextField(L("Value"), text: $model.addition.value)
                    Picker(L("End of the list"), selection: $end) {
                        Text(L("Head")).tag(ListEnd.head)
                        Text(L("Tail")).tag(ListEnd.tail)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                KeyValueWriteButton(model.type == .list ? L("Push") : L("Add")) {
                    let typed = model.addition
                    guard let change, await model.add(change) else { return }
                    if model.addition == typed { model.addition = .init() }
                }
                .disabled(change == nil || model.isBusy || model.edit != nil)
            }
            .textFieldStyle(.roundedBorder)
            if let change { KeyValueCommandText(change: change) }
        }
        .padding(BerryTheme.Space.sm)
    }
}
