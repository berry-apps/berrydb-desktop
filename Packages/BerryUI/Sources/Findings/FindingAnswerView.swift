import BerryGraph
import BerryStore
import SwiftUI

/// What to ask about a finding.
struct FindingQuestion: View {
    let item: FindingsReport.Item
    let editor: FindingAnswerEditor

    var body: some View {
        // A reason to set it aside would read as the answer.
        if editor.draft?.row != .finding(item.id) || editor.draft?.setsAside == false {
            Text(verbatim: FindingWords.question(item.finding.check)).fontWeight(.medium)
        }
    }
}

/// What a person wrote about a finding, and the ways to write, keep and remove
/// that.
struct FindingAnswerView: View {
    let item: FindingsReport.Item
    let model: FindingsModel
    /// Asks before the text goes.
    let onRemove: () -> Void

    private var editor: FindingAnswerEditor { model.answers }

    var body: some View {
        if editor.draft?.row == .finding(item.id) {
            FindingAnswerField(editor: editor)
        } else {
            if let answer = item.answer {
                FindingAnswerText(entry: answer.entry, note: FindingsText.change(answer, of: item.finding))
            }
            if let date = item.dismissedBefore { AnnotationCaption(FindingsText.dismissed(date)) }
            if let offer = model.offers[item.id] {
                AnnotationLine(FindingsText.offer(offer)) { MoveAnswerButton(offer: offer, finding: item.finding, editor: editor) }
            }
            FindingButtons { FindingActions(item: item, model: model, onRemove: onRemove) }
        }
        if let typed = editor.typedBefore.first(where: { $0.row == .finding(item.id) }) { TypedAnswerLine(typed: typed, model: model) }
    }
}

/// What can be done about a finding, beside its answer and in the menu of its
/// row.
struct FindingActions: View {
    let item: FindingsReport.Item
    let model: FindingsModel
    let onRemove: () -> Void
    /// A menu has room for all of them. Elsewhere the rare ones stand in one.
    var isMenu = false

    private var editor: FindingAnswerEditor { model.answers }

    var body: some View {
        let status = item.answer?.status
        Group {
            if status == .answered || status == .setAside || item.answer?.isFromElsewhere == true,
               FindingsText.change(item.answer, of: item.finding) != nil {
                button(FindingsText.keep(item)) { editor.keep(item) }
                    .help(L("The text stays, for what the database has now"))
            }
            // Of a likely relationship a decision is asked for, and a text is
            // the exception.
            let isDecision = item.answer == nil && RelationshipSubject(item.finding) != nil
            if isMenu || !isDecision { answer }
            if status == .answered || isDecision, !isMenu {
                Menu(L("More Actions")) {
                    if isDecision { answer }
                    others
                }
                .fixedSize()
                .accessibilityLabel(L("More Actions") + ": " + FindingWords.title(item.finding))
            } else {
                others
            }
            if isMenu, let offer = model.offers[item.id] { MoveAnswerButton(offer: offer, finding: item.finding, editor: editor) }
        }
        .disabled(editor.isSaving)
    }

    private var answer: some View {
        button(FindingsText.answer(item)) { model.write(about: [item], setsAside: false) }
    }

    @ViewBuilder private var others: some View {
        button(FindingsText.setAside(item)) { model.write(about: [item], setsAside: true) }
        if item.answer != nil {
            // A text of a person cannot be brought back.
            button(FindingsText.remove(item), onRemove)
        } else if item.dismissedBefore != nil {
            button(L("Open Again")) { editor.reopen(item) }
        }
    }

    private func button(_ title: String, _ action: @escaping () -> Void) -> some View {
        FindingButton(title, about: item.finding, action: action)
    }
}

/// Takes an answer whose finding is gone to this one.
private struct MoveAnswerButton: View {
    let offer: SchemaAnnotation
    let finding: Finding
    let editor: FindingAnswerEditor

    var body: some View {
        FindingButton(L("Move It Here"), about: finding) { editor.move(offer, to: finding) }.disabled(editor.isSaving)
    }
}

/// The field for an answer, or for the reason to set findings aside.
struct FindingAnswerField: View {
    @Bindable var editor: FindingAnswerEditor

    var body: some View {
        if let draft = editor.draft {
            let title = FindingsText.fieldTitle(of: draft)
            if let conflict = editor.conflict {
                TypedTextConflict(
                    title: title, conflict: conflict, typed: draft.text, font: .callout, takeOther: { editor.takeOther() },
                    replaceOther: { editor.replaceOther() }
                )
            } else {
                TypedTextField(
                    title: title, showsTitle: true, label: [title, FindingsText.subject(of: draft)].compactMap(\.self).joined(separator: ": "),
                    text: $editor.text, font: .callout, canSave: draft.canSave, isDisabled: editor.isSaving || draft.isSaved,
                    isSaving: editor.isSaving, keyboard: $editor.keyboard, timesAskedFor: editor.timesAskedFor,
                    failure: editor.failure, saveTitle: FindingsText.save(draft), onSave: { editor.save() }, onCancel: { editor.drop() }
                )
                ForEach(FindingsText.effects(of: draft), id: \.self) { AnnotationCaption($0) }
                TypedTextReach(author: editor.work.author(), change: { editor.work.changeAuthor() })
            }
        }
    }
}

/// What was typed about a finding when the text of another window was taken.
private struct TypedAnswerLine: View {
    let typed: FindingAnswerEditor.Draft
    let model: FindingsModel

    var body: some View {
        TypedTextLine(
            text: typed.text, canBringBack: model.answers.canBringBack, bringBack: { model.bringBack(typed) },
            dismiss: { model.answers.forgetTyped(typed) }
        )
    }
}

/// What is typed, or was, about findings that are not in the list now. It asks
/// the model by itself, so that a letter typed does not make the list anew.
struct StrayAnswers: View {
    let model: FindingsModel

    var body: some View {
        if let draft = model.strayDraft {
            about(draft) {
                if draft.isTyped { AnnotationCaption(FindingsText.outOfSight(draft)) }
                FindingAnswerField(editor: model.answers)
            }
        }
        ForEach(model.strayTyped, id: \.row) { typed in about(typed) { TypedAnswerLine(typed: typed, model: model) } }
    }

    private func about(_ draft: FindingAnswerEditor.Draft, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            if let title = FindingsText.subject(of: draft) { Text(databaseText: title).fixedSize(horizontal: false, vertical: true) }
            content()
        }
    }
}

/// What the last step did, with the way back, and what it left undone.
struct AnswerNotices: View {
    let editor: FindingAnswerEditor

    var body: some View {
        if let note = editor.note {
            TabNotice(note, symbol: "exclamationmark.triangle") {
                Button(L("OK")) { editor.forgetNote() }
            }
            .onAppear { NSAccessibility.announce(note) }
        }
        if let done = editor.done {
            UndoNotice(text: FindingsText.done(done), canUndo: editor.canUndo, undo: { editor.undo() }, close: { editor.forgetDone() })
                .id(done.id)
        }
    }
}

/// That a recent query was hidden, with the way back.
struct HiddenQueryNotice: View {
    let model: FindingsModel
    let onBringBack: (String) -> Void

    var body: some View {
        if let insight = model.hiddenQuery {
            UndoNotice(text: L("Not shown again: “\(insight.title)”"), undo: {
                onBringBack(insight.id)
                model.bringBackQuery()
            }, close: { model.forgetHiddenQuery() })
            .id(insight.id)
        }
    }
}

/// What a step did, and what undoes it.
private struct UndoNotice: View {
    let text: String
    var canUndo = true
    let undo: () -> Void
    let close: () -> Void

    var body: some View {
        TabNotice(text, symbol: "checkmark") {
            Button(L("Undo"), action: undo).disabled(!canUndo).accessibilityLabel(L("Undo") + ": " + text)
            Button(L("OK"), action: close)
        }
        // What it was about is gone from the list.
        .onAppear { NSAccessibility.announce(text) }
    }
}

/// The way to set aside all that a check found, with one reason.
struct SetAllAsideView: View {
    let heading: FindingsModel.Heading
    let model: FindingsModel

    var body: some View {
        if model.answers.draft?.row == .check(heading.check) {
            FindingAnswerField(editor: model.answers)
        } else {
            SetAllAsideButton(heading: heading, model: model).buttonStyle(.link)
        }
    }
}

struct SetAllAsideButton: View {
    let heading: FindingsModel.Heading
    let model: FindingsModel

    var body: some View {
        if heading.withoutText.count > 1 {
            let title = FindingsText.setAllAside(heading)
            Button(title) { model.write(about: heading.withoutText, setsAside: true) }
                .disabled(model.answers.isSaving)
                .accessibilityLabel(title + ": " + FindingWords.name(heading.check))
        }
    }
}

/// What a person wrote, who it was, and what to know about it.
struct FindingAnswerText: View {
    let entry: SchemaAnnotation
    let note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(databaseText: entry.value).textSelection(.enabled)
            AnnotationCaption(AnnotationScreenText.byline(entry))
            if let note { AnnotationCaption(note) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// An answer whose finding is gone.
struct LostAnswerRow: View {
    let entry: SchemaAnnotation
    let candidate: Finding?
    let editor: FindingAnswerEditor
    /// Asks before the text goes.
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                if let check = entry.field.check { Text(verbatim: FindingWords.name(check)).fixedSize(horizontal: false, vertical: true) }
                AnnotationCaption(place)
                FindingAnswerText(entry: entry, note: candidate.map { FindingsText.candidate($0) }).font(.callout)
            }
            .accessibilityElement(children: .combine)
            FindingButtons { LostAnswerButtons(entry: entry, candidate: candidate, editor: editor, onDelete: onDelete) }
        }
    }

    private var place: String { AnnotationScreenText.place(entry.place) }
}

struct LostAnswerButtons: View {
    let entry: SchemaAnnotation
    let candidate: Finding?
    let editor: FindingAnswerEditor
    let onDelete: () -> Void

    var body: some View {
        Group {
            if let candidate {
                Button { editor.move(entry, to: candidate) } label: {
                    Text(databaseText: L("Move to “\(AnnotationScreenText.place(candidate.place))”"))
                }
            }
            Button(L("Delete…"), action: onDelete).accessibilityLabel(L("Delete…") + " " + AnnotationScreenText.place(entry.place))
        }
        .disabled(editor.isSaving)
    }
}
