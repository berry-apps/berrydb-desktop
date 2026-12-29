import BerryCore
import BerryDriverKit
import BerryGraph
import SwiftUI

/// One name or description where it stands: the text, which opens for typing
/// with a click, or a quiet way to add it while the person names things.
struct AnnotationValueView: View {
    let editor: AnnotationEditor
    let spot: AnnotationEditor.Spot
    /// The table or column, as the database calls it.
    let name: String
    let font: Font

    var body: some View {
        if editor.draft?.spot == spot {
            AnnotationField(editor: editor, name: name, font: font)
        } else if let entry = editor.entry(spot) {
            let doubts = editor.doubts(of: spot.column)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
                    text(entry)
                    // The line about all of them says it while they are typed.
                    if editor.showsConfirmed(entry, at: spot.column), !editor.isNaming {
                        ConfirmationMark(entry, of: name, note: editor.note(on: entry, at: spot.column))
                    }
                }
                if entry.state == .suggested, entry.source != .person {
                    AnnotationSuggestionLine(editor: editor, items: [.init(spot: spot, entry: entry)], name: name)
                } else if doubts.last?.spot == spot {
                    AnnotationSuggestionLine(editor: editor, items: doubts, name: name)
                }
            }
        } else if editor.isNaming {
            AnnotationAddLinks(editor: editor, spots: [spot], name: name)
        }
        if let typed = editor.setAside.first(where: { $0.spot == spot }) { AnnotationSetAsideLine(editor: editor, typed: typed) }
    }

    private func text(_ entry: SchemaAnnotation) -> some View {
        Button { editor.edit(spot) } label: {
            Text(databaseText: entry.value)
                .font(font)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, BerryTheme.Space.xs)
                .hoverHighlight(cornerRadius: 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // In line with the text around it.
        .padding(.leading, -BerryTheme.Space.xs)
        .help(AnnotationScreenText.byline(entry))
        .accessibilityLabel(AnnotationScreenText.label(spot.field, of: name) + ": " + entry.value)
        .accessibilityHint(L("Click to change it"))
    }

}

/// The mark beside a text that a person confirmed. It opens who and when.
public struct ConfirmationMark: View {
    private let entry: SchemaAnnotation
    private let name: String
    private let note: String?

    /// - Parameter name: the table or column, as the database calls it.
    /// - Parameter note: what else to know, such as what has changed since.
    public init(_ entry: SchemaAnnotation, of name: String, note: String? = nil) {
        (self.entry, self.name, self.note) = (entry, name, note)
    }

    public var body: some View {
        let mark = EvidenceMark.confirmed, panel = panel
        let spoken = mark.spoken + ": " + AnnotationScreenText.label(entry.field, of: name)
        MarkButton(mark: mark, text: nil, question: panel.question, spoken: spoken) { panel }
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    var panel: MarkPanel {
        MarkPanel(
            question: L("Who confirmed this?"), answer: entry.author ?? L("No name given"),
            lines: [.init(label: L("When"), value: AnnotationScreenText.date(entry.changedAt))], note: note
        )
    }
}

/// The ways to add the texts that are missing, in one line.
private struct AnnotationAddLinks: View {
    let editor: AnnotationEditor
    let spots: [AnnotationEditor.Spot]
    let name: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
            ForEach(spots, id: \.self) { spot in
                if spot != spots.first { Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true) }
                Button(AnnotationScreenText.add(spot.field)) { editor.edit(spot) }
                    .buttonStyle(.link)
                    .accessibilityLabel(AnnotationScreenText.add(spot.field, to: name))
            }
        }
        .disabled(editor.isWaiting)
        .font(.caption)
    }
}

/// Asks about texts of one place that nobody has confirmed for what is there
/// now.
private struct AnnotationSuggestionLine: View {
    let editor: AnnotationEditor
    /// One suggestion, or everything that the place has in doubt.
    let items: [AnnotationEditor.Item]
    let name: String

    var body: some View {
        if let first = items.first {
            let isDoubt = first.entry.source == .person
            let label = items.count == 1 ? AnnotationScreenText.label(first.spot.field, of: name) : name
            let confirm = isDoubt ? AnnotationScreenText.here(first.spot.column, of: editor.key) : L("Confirm")
            let question = items.count == 1 ? AnnotationScreenText.delete(first.spot.field, of: name) : L("Delete the texts of “\(name)”?")
            AnnotationLine(isDoubt ? AnnotationScreenText.doubt(items.count) : AnnotationScreenText.suggestion) {
                Button(confirm) { editor.confirm(items) }.accessibilityLabel(confirm + ": " + label)
                Button(L("Move to…")) { editor.work.move(first) }.accessibilityLabel(L("Move to…") + " " + label)
                Button(L("Delete…")) { editor.askToDelete(items) }.accessibilityLabel(L("Delete…") + " " + label)
            }
            .disabled(editor.isSaving || editor.isWaiting)
            .confirmsDeletingTexts(question, isPresented: Binding(
                get: { editor.deleting.first?.spot == first.spot }, set: { if !$0 { editor.stopDeleting() } }
            )) { editor.delete(items) }
        }
    }
}

/// The way back to what was typed when the text of another window was taken.
private struct AnnotationSetAsideLine: View {
    let editor: AnnotationEditor
    let typed: AnnotationEditor.Draft

    var body: some View {
        TypedTextLine(
            text: typed.text, canBringBack: editor.canBringBack, bringBack: { editor.bringBack(typed) },
            dismiss: { editor.forgetTyped(at: typed.spot) }
        )
    }
}

/// What was typed and not saved, with the way back to it.
struct TypedTextLine: View {
    let text: String
    let canBringBack: Bool
    let bringBack: () -> Void
    let dismiss: () -> Void

    var body: some View {
        AnnotationLine(AnnotationScreenText.setAside(text)) {
            Button(L("Bring It Back"), action: bringBack).disabled(!canBringBack)
            Button(L("Dismiss"), action: dismiss)
        }
    }
}

extension View {
    /// The question before texts of a person go for good.
    func confirmsDeletingTexts(_ question: String, isPresented: Binding<Bool>, _ delete: @escaping () -> Void) -> some View {
        confirmationDialog(question, isPresented: isPresented) {
            Button(L("Delete"), role: .destructive, action: delete)
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("This cannot be undone. Nothing changes in the database."))
        }
    }
}

/// A remark in small letters, with what can be done about it behind it or
/// below it.
struct AnnotationLine<Buttons: View>: View {
    private let text: String
    private let mark: EvidenceMark?
    private let font: Font
    private let buttons: Buttons

    init(_ text: String, mark: EvidenceMark? = nil, font: Font = .caption, @ViewBuilder buttons: () -> Buttons) {
        self.text = text
        self.mark = mark
        self.font = font
        self.buttons = buttons()
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                words
                buttons
            }
            VStack(alignment: .leading, spacing: 1) {
                words.fixedSize(horizontal: false, vertical: true)
                HStack(spacing: BerryTheme.Space.sm) { buttons }
            }
        }
        .buttonStyle(.link)
        .font(font)
    }

    private var words: some View {
        Group {
            if let mark {
                EvidenceLabel(mark: mark, text: text, alignment: .firstTextBaseline)
            } else {
                Text(databaseText: text)
            }
        }
        .foregroundStyle(.secondary)
    }
}

/// The field for one text of a person. Return saves and Escape drops what was
/// typed.
struct TypedTextField: View {
    /// Where the keyboard goes when the field comes back at another place on
    /// the screen.
    enum Keyboard {
        /// It had left the field.
        case elsewhere
        /// The field had it last, and gets it unless the person types in
        /// another text by now.
        case here
        /// A person asked for the field, which gets it in any case.
        case askedFor
    }

    let title: String
    /// Whether the title stands above the field, where what is typed can be
    /// meant as one of two things. A field with a text shows no placeholder.
    var showsTitle = false
    /// For VoiceOver, with what the text is about.
    let label: String
    @Binding var text: String
    var lines = 1...8
    let font: Font
    var canSave = true
    /// While it is being saved, or nothing may be typed.
    let isDisabled: Bool
    let isSaving: Bool
    /// Without this it always takes the keyboard.
    var keyboard: Binding<Keyboard>?
    /// Moves when a field that is there already is to get it.
    var timesAskedFor = 0
    /// Why it was not saved.
    let failure: String?
    var saveTitle = L("Save")
    let onSave: () -> Void
    let onCancel: () -> Void
    /// Goes on to the next text. Nil where there is none.
    var onTab: (() -> Void)?
    @State private var hand = KeyboardHand()

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            // VoiceOver has it in the label of the field.
            if showsTitle { Text(verbatim: title).font(font).fontWeight(.medium).accessibilityHidden(true) }
            TextField(showsTitle ? "" : title, text: $text, axis: lines == 1...1 ? .horizontal : .vertical)
                .lineLimit(lines)
                .textFieldStyle(.roundedBorder)
                .font(font)
                .accessibilityLabel(label)
                .onSubmit(onSave)
                .onExitCommand(perform: onCancel)
                .onKeyPress(.tab) {
                    // The last syllable is not in the text yet.
                    guard let onTab, NSApp.keyWindow?.isComposingText != true else { return .ignored }
                    onTab()
                    return .handled
                }
                .disabled(isDisabled)
                .background(KeyboardGiver(hand: hand, keyboard: keyboard))
                // Out of sight in a list it is in no window, and is given the
                // keyboard when it comes into one.
                // A list uses a line again that it made before, which then
                // sees a request that another one has served.
                .onChange(of: timesAskedFor) { Task { hand.giver?.giveIfWanted() } }
                // A field that is disabled loses the keyboard, and stays when
                // the save failed. It can be enabled a moment after this.
                .onChange(of: isSaving) { _, isSaving in if !isSaving, !isDisabled { Task { hand.giver?.giveIfWanted() } } }
            if let failure { ProblemLabel(failure) }
            HStack(spacing: BerryTheme.Space.sm) {
                Button(saveTitle, action: onSave).disabled(!canSave)
                Button(L("Cancel"), action: onCancel)
            }
            .controlSize(.small)
            .disabled(isDisabled)
        }
        .frame(maxWidth: 480, alignment: .leading)
        .padding(.vertical, 2)
        // It appears away from the keyboard focus.
        .onChange(of: failure) { _, failure in
            if let failure { NSAccessibility.announce(failure) }
        }
    }
}

/// Reaches the view behind a field from its view in SwiftUI.
@MainActor
private final class KeyboardHand {
    weak var giver: KeyboardGiver.GiverView?
}

/// Gives the keyboard to the field it is behind, and hears where it goes.
///
/// Both by AppKit: a `FocusState` can stay true when the keyboard has left the
/// field. It takes `true` for no change then, and nobody has the keyboard.
private struct KeyboardGiver: NSViewRepresentable {
    let hand: KeyboardHand
    let keyboard: Binding<TypedTextField.Keyboard>?

    func makeNSView(context: Context) -> GiverView { GiverView() }

    func updateNSView(_ view: GiverView, context: Context) {
        view.keyboard = keyboard
        hand.giver = view
    }

    final class GiverView: NSView {
        fileprivate var keyboard: Binding<TypedTextField.Keyboard>?
        private var observation: NSKeyValueObservation?
        private var hadKeyboard = false

        /// The nearest one, by its place: SwiftUI puts it beside this view.
        private var field: NSTextField? {
            let place = convert(bounds, to: nil)
            for near in sequence(first: self as NSView, next: \.superview) {
                let found = near.firstView { view in
                    (view as? NSTextField)?.isEditable == true && view.convert(view.bounds, to: nil).intersects(place)
                }
                if let found { return found as? NSTextField }
            }
            return nil
        }

        private var hasKeyboard: Bool {
            guard let text = window?.firstResponder as? NSTextView, text.isFieldEditor, let field else { return false }
            return text.delegate === field
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // A field that the person clicks does not have the editor of the
            // window yet, and the line of the field can be on its way out.
            observation = window?.observe(\.firstResponder) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.keyboardMoved() }
            }
            guard window != nil else { return }
            // The field is on its way into the window too, and takes no
            // keyboard before it is there.
            DispatchQueue.main.async { [weak self] in self?.giveIfWanted() }
        }

        /// Gives the field the keyboard, unless the person has gone elsewhere.
        func giveIfWanted() {
            let last = keyboard?.wrappedValue
            // The window that has the keyboard can be another one.
            if last == .elsewhere || (last == .here && window?.isTyping(inList: false) == true) { return }
            guard let window, let field else { return }
            if !hasKeyboard, window.makeFirstResponder(field), let editor = field.currentEditor() {
                // All of it is selected now, and the next letter would replace
                // what is typed already.
                editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
            }
            keyboardMoved()
        }

        private func keyboardMoved() {
            guard let window else { return }
            if hasKeyboard {
                hadKeyboard = true
                keyboard?.wrappedValue = .here
            } else if hadKeyboard {
                hadKeyboard = false
                // No person gives the keyboard to the window.
                if window.firstResponder !== window, keyboard?.wrappedValue == .here { keyboard?.wrappedValue = .elsewhere }
            }
        }
    }
}

/// What another window made of a text while it was typed here, and which of
/// the two stays.
struct TypedTextConflict: View {
    /// Which text it is, where that can be one of two.
    var title: String?
    let conflict: AnnotationMerge.Conflict
    let typed: String
    let font: Font
    let takeOther: () -> Void
    let replaceOther: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            if let title { Text(verbatim: title).font(font).fontWeight(.medium) }
            Text(verbatim: AnnotationScreenText.changedElsewhere(conflict))
            Text(L("Typed text:")).foregroundStyle(.secondary)
            // Emptied to remove the text.
            Text(databaseText: typed.isEmpty ? L("None") : typed).font(font).textSelection(.enabled)
            if let other = conflict.mine {
                Text(L("The text now:")).foregroundStyle(.secondary)
                Text(databaseText: other.value).font(font).textSelection(.enabled)
                Text(verbatim: AnnotationScreenText.person(other)).foregroundStyle(.secondary)
            }
            HStack(spacing: BerryTheme.Space.sm) {
                Button(conflict.mine == nil ? L("Leave It Removed") : L("Use the Other Text"), action: takeOther)
                Button(L("Use the Typed Text"), action: replaceOther)
            }
            .controlSize(.small)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 480, alignment: .leading)
        .padding(.vertical, 2)
        .onAppear { NSAccessibility.announce(AnnotationScreenText.changedElsewhere(conflict)) }
    }
}

/// The field for a name or a description, where it stands.
private struct AnnotationField: View {
    let editor: AnnotationEditor
    let name: String
    let font: Font

    private var field: SchemaAnnotation.Field { editor.draft?.spot.field ?? .displayName }

    private var text: Binding<String> {
        Binding(get: { editor.draft?.text ?? "" }, set: { editor.draft?.text = $0 })
    }

    var body: some View {
        if let conflict = editor.conflict {
            TypedTextConflict(
                conflict: conflict, typed: text.wrappedValue, font: font, takeOther: { editor.takeOther() },
                replaceOther: { editor.replaceOther() }
            )
        } else {
            TypedTextField(
                title: AnnotationScreenText.field(field), label: AnnotationScreenText.label(field, of: name), text: text,
                lines: field == .displayName ? 1...1 : 1...8, font: font, isDisabled: editor.isSaving || editor.isHeld,
                isSaving: editor.isSaving, failure: editor.savingFailure, onSave: { editor.save() }, onCancel: { editor.drop() },
                onTab: { editor.goOn() }
            )
        }
    }
}

/// The field for a column that is not in the list of the page, so that what is
/// typed for it stays in sight.
struct AnnotationStrayField: View {
    let editor: AnnotationEditor

    var body: some View {
        if let column = editor.strayColumn, let field = editor.draft?.spot.field {
            VStack(alignment: .leading, spacing: 1) {
                Text(databaseText: AnnotationScreenText.label(field, of: column)).font(.caption).foregroundStyle(.secondary)
                AnnotationField(editor: editor, name: column, font: .callout)
            }
        }
        ForEach(editor.setAside, id: \.spot) { typed in
            if let column = editor.strayColumn(of: typed.spot) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(databaseText: AnnotationScreenText.label(typed.spot.field, of: column)).font(.caption).foregroundStyle(.secondary)
                    AnnotationSetAsideLine(editor: editor, typed: typed)
                }
            }
        }
    }
}

/// While names are typed: who sees them, and in whose name they are confirmed.
struct AnnotationReachLine: View {
    let editor: AnnotationEditor

    var body: some View {
        if editor.isNaming { TypedTextReach(author: editor.work.author(), change: { editor.work.changeAuthor() }) }
    }
}

/// Who sees what is typed, and in whose name it is saved.
struct TypedTextReach: View {
    /// The outer nil says that nobody was asked for it yet.
    let author: String??
    let change: () -> Void

    var body: some View {
        AnnotationLine(AnnotationScreenText.reach(author)) {
            if author != nil { Button(L("Change…"), action: change) }
        }
    }
}

/// Says that a text was confirmed for something that has changed since.
struct AnnotationStandingView: View {
    let editor: AnnotationEditor
    /// Nil for the table or view itself.
    let column: String?

    var body: some View {
        if !editor.changes(of: column).isEmpty {
            AnnotationLine(editor.whatChanged(since: editor.entries(of: column).map(\.entry), at: column)) {
                Button(L("Still Right")) { editor.confirmAgain(column) }
                    .help(L("Confirm the text for what the database has now"))
                    .accessibilityLabel(L("Still Right") + ": " + (column ?? editor.key.name))
                    .disabled(editor.isSaving || editor.isWaiting)
            }
        }
        if editor.isNaming, editor.entries(of: column).contains(where: { editor.standing(of: $0.entry, at: column) == .notChecked }) {
            EvidenceLabel(mark: .notChecked, text: AnnotationScreenText.standingNotKnown)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// The texts of one column below its row, and nothing where there are none.
/// The comment of the database is among them on a page without names too.
struct AnnotationColumnLines: View {
    let state: ObjectTabState
    /// Nil where the page has no names.
    let editor: AnnotationEditor?
    let column: String

    var body: some View {
        let comment = comment
        if comment != nil || hasNames {
            VStack(alignment: .leading, spacing: 2) {
                if let editor { texts(editor) }
                if let comment {
                    CommentLines(
                        text: CommentText.onPage(comment, description: editor?.entry(.init(column: column, field: .description))?.value),
                        column: column
                    )
                }
                if let editor { AnnotationStandingView(editor: editor, column: column) }
            }
            .padding(.leading, BerryTheme.Space.md)
            .padding(.bottom, BerryTheme.Space.xs)
        }
    }

    private var spots: [AnnotationEditor.Spot] { AnnotationEditor.Spot.fields.map { .init(column: column, field: $0) } }

    private var comment: String? {
        if case .text(let comment) = state.comment(ofColumn: column) { comment } else { nil }
    }

    private var hasNames: Bool { editor.map { $0.isNaming || hasTexts($0) } ?? false }

    /// Also one that is typed, or was.
    private func hasTexts(_ editor: AnnotationEditor) -> Bool {
        let open = [editor.draft].compactMap(\.self) + editor.setAside
        return spots.contains { spot in editor.entry(spot) != nil || open.contains { $0.spot == spot } }
    }

    @ViewBuilder
    private func texts(_ editor: AnnotationEditor) -> some View {
        if hasTexts(editor) {
            ForEach(spots, id: \.self) { spot in
                AnnotationValueView(editor: editor, spot: spot, name: column, font: spot.field == .displayName ? .callout : .caption)
            }
        } else if editor.isNaming {
            AnnotationAddLinks(editor: editor, spots: spots, name: column)
        }
    }
}

/// The start of a comment and a way to see the rest, so that one with a list
/// of codes does not push the next columns out of sight.
struct CommentLines: View {
    private let text: String
    private let column: String
    @State private var height: CGFloat = 0
    @State private var wholeHeight: CGFloat = 0
    @State private var showsAll: Bool

    /// - Parameter showsAll: whether it starts with the whole text.
    init(text: String, column: String, showsAll: Bool = false) {
        self.text = text
        self.column = column
        _showsAll = State(initialValue: showsAll)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(databaseText: text)
                .lineLimit(showsAll ? nil : 3)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                .background(alignment: .topLeading) {
                    // As high as the whole text at this width.
                    Text(databaseText: text)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wholeHeight = $0 }
                        .hidden()
                }
            if showsAll || wholeHeight > height + 1 {
                let title = showsAll ? L("Show Less") : L("Show More")
                Button(title) { showsAll.toggle() }
                    .buttonStyle(.link)
                    .accessibilityLabel(title + ": " + column)
            }
        }
        .font(.caption)
    }
}

/// Opens and closes the ways to add a name. It stands behind words that are
/// there anyway, so that a page without names is as high as before.
struct AnnotationToggle<Words: View>: View {
    let editor: AnnotationEditor
    @ViewBuilder let words: Words

    private var title: String { editor.isNaming ? L("Done Naming") : L("Add Names") }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                words
                button.labelStyle(.titleOnly)
            }
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                words
                button.labelStyle(.iconOnly)
            }
        }
    }

    private var button: some View {
        Button(title, systemImage: editor.isNaming ? "checkmark" : "character.cursor.ibeam") { editor.toggleNaming() }
            .buttonStyle(.link)
            .disabled(editor.isWaiting)
            .help(title + "\n" + L("Give the table and its columns names and descriptions of your own. They are kept in BerryDB, and nothing changes in the database."))
    }
}

/// What the page says once about all of its names, one at a time.
struct AnnotationNotices: View {
    let editor: AnnotationEditor
    let driver: DriverID
    @State private var showsElsewhere = false

    var body: some View {
        if let failure = editor.failure {
            TabNotice(L("The names and descriptions could not be read. \(failure)"), symbol: "exclamationmark.triangle.fill", color: .orange) {
                Button(L("Try Again")) { Task { await editor.load() } }
            }
        } else if editor.isWaiting {
            TabNotice(AnnotationScreenText.waiting) {}
        } else if let offer = editor.work.offer() {
            TabNotice(AnnotationScreenText.offer(offer)) {
                Button(L("Review…")) { editor.work.reviewOffer() }
                Button(L("Not Now")) { editor.work.declineOffer() }
            }
        } else if editor.showsPlaceNotice {
            TabNotice(AnnotationScreenText.fromElsewhere(driver)) {
                Button(L("Show…")) { showsElsewhere = true }
                    .popover(isPresented: $showsElsewhere, arrowEdge: .bottom) { elsewhere }
                Button(L("Not Now")) { editor.work.hidePlaceNotice() }
            }
        }
    }

    private var elsewhere: some View {
        let items = editor.fromElsewhere
        return VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Text(L("Written while the connection led elsewhere")).font(.headline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(databaseText: item.spot.column ?? editor.key.name).font(.caption).fontDesign(.monospaced)
                            Text(databaseText: item.entry.value).font(.callout)
                            Text(verbatim: AnnotationScreenText.byline(item.entry)).font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
            Text(L("They are shown and used all the same."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Button(L("All Still Right")) {
                editor.confirm(items)
                showsElsewhere = false
            }
            .disabled(items.isEmpty || editor.isSaving || editor.isWaiting)
        }
        .padding()
        .frame(width: 300)
    }
}
