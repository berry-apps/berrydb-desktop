import BerryDataSourceKit
import BerryDriverKit
import SwiftUI

/// The fields of a document that changed on the server while it was edited,
/// with what can be saved for each. The versions stand side by side, and one
/// below the other where there is no room for that.
///
/// The keys belong to buttons, which get them also when the system does not
/// move the keyboard to buttons with Tab: Command with the up and down arrows
/// goes through the fields, and with a number takes the option that has it.
struct DocumentConflictView: View {
    @Bindable var editor: DocumentEditor
    let conflict: DocumentConflict
    let session: DataSourceSession?

    @State private var isNarrow = false

    var body: some View {
        VStack(spacing: 0) {
            summary.padding(BerryTheme.Space.md)
            Divider()
            fields
            Divider()
            footer.padding(BerryTheme.Space.md)
        }
        .background { keys }
        .disabled(editor.isReading || editor.isSaving)
        .onGeometryChange(for: Bool.self) { $0.size.width < 560 } action: { isNarrow = $0 }
        .onAppear { sayProgress() }
        .onChange(of: editor.isReading) { sayProgress() }
        .onChange(of: conflict.spoken) { _, spoken in say(spoken) }
    }

    /// The page took the place of another one, or the versions were compared
    /// again.
    private func sayProgress() {
        if let progress = editor.progressToSay { say(progress) }
    }

    private func say(_ text: String) {
        if !text.isEmpty { AccessibilityNotification.Announcement(text).post() }
    }

    // MARK: Summary

    private var summary: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Label(
                L("The document on the server is no longer as it was opened here, so the save was stopped. Look at the fields that differ, then save again."),
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: BerryTheme.Space.sm) {
                Text(conflict.progress).font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HStack(spacing: BerryTheme.Space.xs) {
                    Button { editor.conflict?.move(by: -1) } label: { Image(systemName: "chevron.up") }
                        .keyboardShortcut(.upArrow, modifiers: .command)
                        .iconName(L("Previous Field") + "  ⌘↑", spoken: L("Previous Field"))
                    Button { editor.conflict?.move(by: 1) } label: { Image(systemName: "chevron.down") }
                        .keyboardShortcut(.downArrow, modifiers: .command)
                        .iconName(L("Next Field") + "  ⌘↓", spoken: L("Next Field"))
                }
            }
            row {
                Button(L("All Values from the Server")) { editor.conflict?.chooseAll(.server) }
                    .help(Text(verbatim: "⌥⌘1"))
                    .keyboardShortcut("1", modifiers: [.command, .option])
                    .accessibilityHint(L("Chooses the server’s value for each field that you changed."))
                Button(L("All of My Changes")) { editor.conflict?.chooseAll(.mine) }
                    .help(Text(verbatim: "⌥⌘2"))
                    .keyboardShortcut("2", modifiers: [.command, .option])
                    .accessibilityHint(L("Chooses your value for each field that you changed. What only the server changed stays."))
                if !isNarrow { Spacer(minLength: 0) }
                HStack(spacing: BerryTheme.Space.xs) {
                    if editor.isReading { ProgressView().controlSize(.small) }
                    Text(L("Read at \(conflict.readAt.formatted(date: .omitted, time: .standard))"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(L("Read Again")) { Task { await editor.readAgain() } }
                        .help(Text(verbatim: "⌘R"))
                        .keyboardShortcut("r", modifiers: .command)
                        .accessibilityHint(L("Reads the document from the server. Choices for fields that did not change stay."))
                }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Side by side, or below each other where it is narrow.
    private func row(@ViewBuilder _ content: () -> some View) -> some View {
        let layout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: BerryTheme.Space.sm))
            : AnyLayout(HStackLayout(spacing: BerryTheme.Space.sm))
        return layout { content() }
    }

    // MARK: Fields

    private var fields: some View {
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(conflict.decisions) { field($0) }
                    if !conflict.others.isEmpty { others }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .onChange(of: conflict.selection) { _, key in if let key { scroller.scrollTo(key) } }
        }
    }

    @ViewBuilder
    private var others: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(L("Go together without a choice")).font(.headline).accessibilityAddTraits(.isHeader)
            if !conflict.showsOthers {
                Button(L("Show Fields (\(conflict.others.count))")) { editor.conflict?.showOthers() }
            }
        }
        .padding(BerryTheme.Space.md)
        Divider()
        if conflict.showsOthers {
            ForEach(conflict.others) { field($0) }
        }
    }

    private func field(_ row: DocumentConflict.Row) -> some View {
        VStack(spacing: 0) {
            ConflictFieldView(
                row: row, field: conflict.field(of: row), isSelected: conflict.selection == row.id,
                showsWhole: conflict.shownWhole.contains(row.id), isNarrow: isNarrow,
                choose: { editor.conflict?.choose($0, for: row.id) }, toggleWhole: { editor.conflict?.toggleWhole(row.id) }
            )
            Divider()
        }
    }

    /// The options show their numbers at the selected field.
    private var keys: some View {
        Group {
            ForEach(1...3, id: \.self) { number in
                Button(L("Option \(number)")) { editor.conflict?.choose(number: number) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
            }
            Button(L("Show Whole Values")) { editor.conflict?.toggleWholeOfSelection() }
                .keyboardShortcut("0", modifiers: .command)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            if let message = editor.message {
                Label { Text(verbatim: message) } icon: { StatusSymbol(mark: .failed) }
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(hint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: BerryTheme.Space.sm) {
                Spacer(minLength: 0)
                Button(L("Keep Editing")) { editor.keepEditing() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint(L("Your changes stay, and nothing is saved."))
                Button(conflict.takesOnlyServer ? L("Discard My Changes…") : L("Review…")) { editor.reviewChoices(on: session) }
                    .keyboardShortcut(ShortcutStore.shared.keyboardShortcut(for: .saveSQL))
                    .buttonStyle(.borderedProminent)
                    .disabled(conflict.openCount > 0 || !editor.canWrite)
                    .help(Text(verbatim: ShortcutStore.shared.shortcut(for: .saveSQL).display))
                    .accessibilityHint(reviewHint)
                    // Nothing brings them back: the undo history belongs to
                    // the version that was opened.
                    .confirmationDialog(L("Discard your changes to this document?"), isPresented: $editor.asksToDiscard) {
                        Button(L("Discard"), role: .destructive) { editor.takeServer() }
                        Button(L("Cancel"), role: .cancel) {}
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var reviewHint: String {
        conflict.takesOnlyServer ? L("Shows the document as it is on the server.") : L("Shows what will be saved, before anything is sent.")
    }

    private var hint: String {
        let other = L("To save another value than these, keep editing, change it and review again. Your other choices stay.")
        guard editor.kind == .vector else { return other }
        return other + " " + L("Qdrant is asked once more right before the save. If the same field changes after that, the save overwrites it unnoticed.")
    }
}

/// One field: what became of it, and its value in each version. Those that
/// can be saved are buttons.
private struct ConflictFieldView: View {
    let row: DocumentConflict.Row
    let field: DocumentConflict.Field
    let isSelected: Bool
    let showsWhole: Bool
    let isNarrow: Bool
    let choose: (DocumentConflict.Option) -> Void
    let toggleWhole: () -> Void

    var body: some View {
        let texts = showsWhole ? row.whole ?? row.texts : row.texts
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(verbatim: row.oldName.map { "\($0) → \(row.name)" } ?? row.name)
                .font(.system(.callout, design: .monospaced).weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
            Label { Text(status) } icon: { Image(systemName: symbol).foregroundStyle(color) }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            if let note = row.note {
                Text(verbatim: note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            values(texts)
            if row.whole != nil {
                Button(showsWhole ? L("Show Where They Differ") : L("Show Whole Values"), action: toggleWhole)
                    .buttonStyle(.link)
                    .font(.caption)
                    .help(Text(verbatim: "⌘0"))
            }
        }
        .padding(BerryTheme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? BerryTheme.accent.opacity(0.08) : Color.clear)
        .overlay(alignment: .leading) {
            if isSelected { Rectangle().fill(BerryTheme.accent).frame(width: 3) }
        }
    }

    // MARK: Values

    @ViewBuilder
    private func values(_ texts: DocumentConflict.Texts) -> some View {
        let layout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: BerryTheme.Space.xs))
            : AnyLayout(HStackLayout(alignment: .top, spacing: BerryTheme.Space.sm))
        layout {
            version(L("When you opened it"), texts.opened)
            if field.options.isEmpty { version(L("On the server now"), texts.server) }
            // The third one takes a line of its own: side by side, four
            // would leave no room for the values.
            ForEach(field.options.prefix(2), id: \.self) { option($0, texts) }
        }
        .fixedSize(horizontal: false, vertical: true)
        ForEach(field.options.dropFirst(2), id: \.self) { option($0, texts) }
    }

    private func version(_ title: String, _ text: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).font(.caption).foregroundStyle(.secondary)
            value(text)
        }
        .padding(BerryTheme.Space.sm)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    private func option(_ option: DocumentConflict.Option, _ texts: DocumentConflict.Texts) -> some View {
        let isChosen = field.choice == option, title = DocumentConflict.title(of: option, for: field)
        let text = texts.value(of: option)
        let shape = RoundedRectangle(cornerRadius: BerryTheme.Radius.control)
        return Button { choose(option) } label: {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
                Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isChosen ? BerryTheme.accent : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).font(.caption.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    value(text)
                }
                Spacer(minLength: 0)
                if isSelected, let number = field.options.firstIndex(of: option) {
                    Text(verbatim: "⌘\(number + 1)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(BerryTheme.Space.sm)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .overlay { shape.stroke(isChosen ? BerryTheme.accent : Color.primary.opacity(0.2), lineWidth: isChosen ? 1.5 : 1) }
        .accessibilityLabel(Text(verbatim: "\(row.name): \(title)"))
        .accessibilityValue(Text(verbatim: text ?? L("No field")))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func value(_ text: String?) -> some View {
        Text(verbatim: text ?? L("No field"))
            .font(.system(.callout, design: .monospaced))
            .foregroundStyle(text == nil ? .secondary : .primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Status

    private var status: String {
        switch DocumentConflict.status(of: field) {
        case .open: L("Not chosen yet")
        case .openAgain: L("Changed on the server once more. Choose again.")
        case .chosen: L("Chosen")
        case .onlyMine: field.choice == .server ? L("Changed only by you. The change will not be saved.") : L("Changed only by you")
        case .onlyServer: L("Changed only on the server, and stays like that")
        case .same: L("Changed to the same value here and on the server")
        }
    }

    private var symbol: String {
        switch DocumentConflict.status(of: field) {
        case .open, .openAgain: "questionmark.circle.fill"
        case .chosen: "checkmark.circle.fill"
        case .onlyMine: "pencil.circle"
        case .onlyServer: "arrow.down.circle"
        case .same: "equal.circle"
        }
    }

    private var color: Color {
        switch DocumentConflict.status(of: field) {
        case .open, .openAgain: .orange
        case .chosen: .green
        case .onlyMine, .onlyServer, .same: .secondary
        }
    }
}
