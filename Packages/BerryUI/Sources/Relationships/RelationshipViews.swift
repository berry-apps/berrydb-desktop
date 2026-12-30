import BerryGraph
import BerryStore
import SwiftUI

/// What a person can say about a relationship that no foreign key declares:
/// that it is one, that it is none, and, once it was said, that it was not.
struct RelationshipDecisionButtons: View {
    let subject: RelationshipSubject
    let known: RelationshipDecisions?
    let editor: FindingAnswerEditor
    /// Nil for what goes with the decision that counts.
    var offered: [RelationshipDecisions.Decision]?
    /// Shows what a confirmation takes the place of. Nil where that is on the
    /// screen.
    var showReplaced: (() -> Void)?

    var body: some View {
        ForEach(offered ?? (known?.standing(subject) == nil ? [.confirm, .reject] : [.takeBack]), id: \.self) { decision in
            let show = decision == .confirm && known?.replaced(by: subject) != nil ? showReplaced : nil
            let title = RelationshipText.title(decision) + (show == nil ? "" : "…")
            Button(title) {
                if let show { show() } else { editor.decide(RelationshipChoice(decision, subject, in: known)) }
            }
                // Many can be on the screen, so each says which it is for.
                .accessibilityLabel(title + ": " + RelationshipText.title(subject))
        }
        .disabled(editor.isSaving)
    }
}

/// Who decided, or what a confirmation would replace.
struct RelationshipDecisionLine: View {
    let subject: RelationshipSubject
    let known: RelationshipDecisions?

    var body: some View {
        if let standing = known?.standing(subject) {
            RelationshipByline(standing: standing)
        } else if let other = known?.replaced(by: subject) {
            AnnotationCaption(RelationshipText.replaced(other))
        }
    }
}

private struct RelationshipByline: View {
    let standing: RelationshipDecisions.Standing

    var body: some View {
        let text = AnnotationScreenText.byline(standing.entry)
        if standing.isConfirmed {
            EvidenceLabel(mark: .confirmed, text: text, alignment: .firstTextBaseline).font(.caption).foregroundStyle(.secondary)
        } else {
            AnnotationCaption(text)
        }
    }
}

/// What a reading counted. The lines belong together: a match can be by
/// chance, and the lines after the first say how much that is worth.
struct RelationshipCheckLines: View {
    let check: RelationshipCheck

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            ForEach(RelationshipWords.lines(check), id: \.self) { Text(databaseText: $0).textSelection(.enabled) }
            // A finding has such a button of its own beside this one.
            EvidenceButton(
                evidence: check.evidence.timed(by: Date()), text: L("How is this known?"), spoken: L("How is this known?") + " " + RelationshipText.title(check.key)
            )
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What the rows of a relationship say, the way to read them, and beside that
/// button those that belong to the screen. Each place needs a view of its own.
struct RelationshipRowsView<Buttons: View>: View {
    let place: RelationshipPlace
    /// The relationship, as far as it is known before its rows are: what was
    /// counted of it is shown at once, and also where they cannot be read.
    var known: RelationshipSubject?
    let model: RelationshipRowsModel
    /// Of the schema that the screen shows.
    let read: @MainActor (RelationshipPlace) async -> RelationshipRows?
    /// Moves with that schema.
    var readAt: Date?
    /// As in `RelationshipRowsModel.Open`.
    var row: FindingsModel.RowID?
    @ViewBuilder let buttons: Buttons

    @State private var rows: RelationshipRows?
    @FocusState private var isButtonFocused: Bool
    @AccessibilityFocusState private var isButtonSpoken: Bool

    private var open: RelationshipRowsModel.Open? { model.open.flatMap { $0.place == place && $0.row == row ? $0 : nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            // Until there are newer numbers in the panel.
            if open?.reading.result == nil, let subject = place.subject(of: rows, or: known), let check = model.checks[subject] {
                lines(check, of: rows)
                AnnotationCaption(RelationshipText.read(check, model.known.change(of: subject)))
            }
            if let rows, rows.hasIndex == false { AnnotationCaption(RelationshipText.noIndex(rows.key)) }
            FindingButtons {
                if let rows, rows.reading != nil, model.canRead() {
                    let title = L("Check the Rows…")
                    Button(title) { model.openCheck(place, rows, in: row) }
                        .disabled(open != nil)
                        .focused($isButtonFocused)
                        .accessibilityFocused($isButtonSpoken)
                        .accessibilityLabel(title + ": " + RelationshipText.title(rows.key))
                }
                buttons
            }
            if let open {
                ReadingPanel(open.reading, onClose: { close() }) { result in lines(open.rows.check(result), of: open.rows) }
                    .id(ObjectIdentifier(open.reading))
            }
        }
        .task(id: readAt) { rows = await read(place) }
    }

    /// The keyboard goes back to where the panel was opened, which can be used
    /// again only after the next drawing.
    private func close() {
        model.close()
        Task { (isButtonFocused, isButtonSpoken) = (true, true) }
    }

    private func lines(_ check: RelationshipCheck, of rows: RelationshipRows?) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            RelationshipCheckLines(check: check)
            if let count = check.withoutParent, count > 0, let dialect = model.dialect(), let statement = rows?.rowsWithoutParent(in: dialect) {
                Button(L("Open These Rows in the Editor")) { model.openStatement(statement) }
                    .buttonStyle(.link)
                    .help(L("Puts the statement in a new editor tab and does not run it"))
            }
        }
    }
}

/// What people decided for the same columns: each target with the way to
/// decide it again. A decision that has lost its effect says why.
struct DecidedRelationshipRow: View {
    let decided: FindingsModel.Decided
    let known: RelationshipDecisions?
    let editor: FindingAnswerEditor

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            ForEach(decided.standing, id: \.subject) { standing in
                VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                    Text(databaseText: RelationshipText.title(standing.subject))
                    RelationshipByline(standing: standing)
                    if standing.isDeclared { AnnotationCaption(RelationshipText.declared) }
                    FindingButtons { RelationshipDecisionButtons(subject: standing.subject, known: known, editor: editor) }
                }
            }
            ForEach(Array(decided.unsettled.enumerated()), id: \.offset) { _, unsettled in
                VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                    Text(databaseText: RelationshipText.title(unsettled))
                    AnnotationCaption(field(unsettled) + ". " + RelationshipText.problem(unsettled.problem))
                    FindingButtons { UnsettledButtons(unsettled: unsettled, known: known, editor: editor) }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .contextMenu { DecidedRelationshipMenu(decided: decided, known: known, editor: editor) }
    }

    /// What was said, and by whom: "Refers to" or "Does not refer to".
    private func field(_ unsettled: RelationshipDecisions.Unsettled) -> String {
        AnnotationScreenText.field(unsettled.entry.field) + " · " + AnnotationScreenText.byline(unsettled.entry)
    }
}

/// The buttons of the row for its menu. A list opens it for the selected row
/// too, whose buttons the keys of the list do not reach.
struct DecidedRelationshipMenu: View {
    let decided: FindingsModel.Decided
    let known: RelationshipDecisions?
    let editor: FindingAnswerEditor

    var body: some View {
        ForEach(decided.standing, id: \.subject) { standing in
            Section(RelationshipText.title(standing.subject)) {
                RelationshipDecisionButtons(subject: standing.subject, known: known, editor: editor)
            }
        }
        ForEach(Array(decided.unsettled.enumerated()), id: \.offset) { _, unsettled in
            Section(RelationshipText.title(unsettled)) { UnsettledButtons(unsettled: unsettled, known: known, editor: editor) }
        }
    }
}

/// A target that is gone can only be taken back. What cannot be read is left
/// to the version that wrote it.
private struct UnsettledButtons: View {
    let unsettled: RelationshipDecisions.Unsettled
    let known: RelationshipDecisions?
    let editor: FindingAnswerEditor

    var body: some View {
        if let subject = unsettled.subject, let offered {
            RelationshipDecisionButtons(subject: subject, known: known, editor: editor, offered: offered)
        }
    }

    private var offered: [RelationshipDecisions.Decision]? {
        switch unsettled.problem {
        case .inDoubt, .contradicted: [.confirm, .reject, .takeBack]
        case .noTarget, .noColumn: [.takeBack]
        case .ofLaterVersion: nil
        }
    }
}
