import BerryGraph
import BerryStore
import SwiftUI

/// A line that opens what stands below it.
struct FindingDisclosure: View {
    /// Nil where the words are about the check and not about what it found.
    var mark: EvidenceMark?
    let title: String
    /// Beside the title, such as the schema of the table.
    var note: String?
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                if let mark { Image(systemName: mark.symbolName).imageScale(.small).help(mark.spoken) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(databaseText: title).fixedSize(horizontal: false, vertical: true)
                    if let note { AnnotationCaption(note) }
                }
                Spacer(minLength: BerryTheme.Space.sm)
                Image(systemName: isOpen ? "chevron.down" : "chevron.right").imageScale(.small).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([mark?.spoken, title, note].compactMap(\.self).joined(separator: ". "))
        .accessibilityValue(isOpen ? L("Expanded") : L("Collapsed"))
    }
}

/// The line of a finding, which opens what `FindingDetail` says.
struct FindingRow: View {
    let item: FindingsReport.Item
    /// Nil where all tables are in one schema.
    let schema: String?
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        FindingDisclosure(
            mark: item.finding.evidence.mark, title: FindingWords.title(item.finding), note: note, isOpen: isOpen, toggle: toggle
        )
    }

    /// An open row says beside the answer what has changed.
    private var note: String? {
        let parts = [schema.map { L("Schema: \($0)") }, isOpen ? nil : FindingsText.knownChange(item.answer)].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// What a finding means, how it is known, what to ask, and what can be done.
struct FindingDetail: View {
    let item: FindingsReport.Item
    let model: FindingsModel
    var relationships = RelationshipRowsModel()
    var readRows: @MainActor (RelationshipPlace) async -> RelationshipRows? = { _ in nil }
    let onReveal: (SchemaObjectKey) -> Void
    /// See `FindingTableButtons`.
    var onRevealColumn: ((SchemaObjectKey, String) -> Void)?
    let onOpenSQL: (String) -> Void
    /// Asks before the text goes.
    let onRemove: () -> Void

    private var finding: Finding { item.finding }
    /// Nil for a finding about anything else than a likely relationship.
    private var subject: RelationshipSubject? { RelationshipSubject(finding) }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            let words = FindingWords.explanation(finding, beside: relationships.check(beside: finding))
            // What was counted has its own button below.
            if !words.isEmpty {
                Text(databaseText: words)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                EvidenceButton(
                    evidence: finding.evidence, text: L("How is this known?"), spoken: L("How is this known?") + " " + FindingWords.title(finding)
                )
            }
            FindingQuestion(item: item, editor: model.answers)
            if let place = RelationshipPlace(finding) {
                let known = model.report?.relationships?.decisions
                if let subject { RelationshipDecisionLine(subject: subject, known: known) }
                RelationshipRowsView(
                    place: place, known: RelationshipRowsModel.subject(beside: finding), model: relationships, read: readRows,
                    readAt: model.report?.schemaReadAt, row: .finding(finding.id)
                ) {
                    if let subject { RelationshipDecisionButtons(subject: subject, known: known, editor: model.answers) }
                }
                // The finding stays while its first relationship becomes another.
                .id(place)
            }
            FindingAnswerView(item: item, model: model, onRemove: onRemove)
            FindingButtons {
                FindingTableButtons(item: item, onReveal: onReveal, onRevealColumn: onRevealColumn, onOpenSQL: onOpenSQL)
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, BerryTheme.Space.lg)
    }
}

/// The line of a relationship whose rows only a reading can tell about, which
/// opens what `RelationshipToCheckDetail` says.
struct RelationshipToCheckRow: View {
    let item: RowsToCheck.Item
    let checks: RelationshipChecks
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        FindingDisclosure(title: RelationshipText.title(item.subject), note: isOpen ? nil : note, isOpen: isOpen, toggle: toggle)
    }

    /// An open row says it below. That nobody counted stands above the list, and
    /// the rows of a small table are read at once.
    private var note: String? {
        checks.all[item.subject].map { RelationshipText.read($0, checks.change(of: item.subject)) } ?? FindingsText.size(of: item)
    }
}

/// What the rows of such a relationship say, and the way to read them.
struct RelationshipToCheckDetail: View {
    let item: RowsToCheck.Item
    let model: FindingsModel
    let relationships: RelationshipRowsModel
    let readRows: @MainActor (RelationshipPlace) async -> RelationshipRows?
    let onReveal: (SchemaObjectKey) -> Void
    /// See `FindingTableButtons`.
    var onRevealColumn: ((SchemaObjectKey, String) -> Void)?

    var body: some View {
        let place = RelationshipPlace(item)
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            if item.declaration == .notDeclared {
                RelationshipDecisionLine(subject: item.subject, known: model.report?.relationships?.decisions)
            }
            // What was counted says it below.
            if relationships.check(of: item.subject) == nil { AnnotationCaption(RelationshipWords.declaration(item.declaration)) }
            RelationshipRowsView(
                place: place, known: item.subject, model: relationships, read: readRows, readAt: model.report?.schemaReadAt, row: .toCheck(place)
            ) { RelationshipTableButton(subject: item.subject, onReveal: onReveal, onRevealColumn: onRevealColumn) }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, BerryTheme.Space.lg)
    }
}

/// Many can be on the screen, so each says which it is for.
struct RelationshipTableButton: View {
    let subject: RelationshipSubject
    let onReveal: (SchemaObjectKey) -> Void
    /// See `FindingTableButtons`.
    var onRevealColumn: ((SchemaObjectKey, String) -> Void)?

    /// At the first of its columns.
    func openTable() {
        if let column = subject.columns.first, let onRevealColumn { onRevealColumn(subject.table, column) } else { onReveal(subject.table) }
    }

    var body: some View {
        Button(L("Open Table")) { openTable() }.accessibilityLabel(L("Open Table") + ": " + RelationshipText.title(subject))
    }
}

/// What can be done with the table of a finding.
struct FindingTableButtons: View {
    let item: FindingsReport.Item
    let onReveal: (SchemaObjectKey) -> Void
    /// For a finding about a column. Without it the table opens as for any
    /// other.
    var onRevealColumn: ((SchemaObjectKey, String) -> Void)?
    let onOpenSQL: (String) -> Void

    func openTable() {
        let finding = item.finding
        if let column = finding.column, let onRevealColumn { onRevealColumn(finding.table, column) } else { onReveal(finding.table) }
    }

    var body: some View {
        FindingButton(L("Open Table"), about: item.finding) { openTable() }
        // Whoever answered it said what the index is for.
        if item.state == .open, let sql = item.finding.suggestedSQL {
            FindingButton(L("Open DROP INDEX in Editor"), about: item.finding) { onOpenSQL(sql) }
        }
    }
}

/// What the plan of a query that ran lately shows.
struct RecentQueryRow: View {
    let insight: Insight
    let onReveal: (SchemaObjectKey) -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Text(databaseText: insight.title)
            Text(databaseText: insight.detail).font(.callout).foregroundStyle(.secondary)
            FindingButtons { RecentQueryButtons(insight: insight, onReveal: onReveal, onDismiss: onDismiss) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct RecentQueryButtons: View {
    let insight: Insight
    let onReveal: (SchemaObjectKey) -> Void
    let onDismiss: () -> Void

    var body: some View {
        if let table = insight.target {
            Button(L("Open Table")) { onReveal(table) }.accessibilityLabel(L("Open Table") + ": " + insight.title)
        }
        Button(L("Don't Show Again"), action: onDismiss).accessibilityLabel(L("Don't Show Again") + ": " + insight.title)
    }
}

/// Many findings can be open at once, so each button says which it is for.
struct FindingButton: View {
    let title: String
    let finding: Finding
    let action: () -> Void

    init(_ title: String, about finding: Finding, action: @escaping () -> Void) {
        self.title = title
        self.finding = finding
        self.action = action
    }

    var body: some View {
        Button(title, action: action).accessibilityLabel(title + ": " + FindingWords.title(finding))
    }
}

/// Beside each other, or one below the other where the pane is narrow.
struct FindingButtons<Buttons: View>: View {
    @ViewBuilder let buttons: Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: BerryTheme.Space.sm) { buttons }.fixedSize()
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) { buttons }
        }
        .controlSize(.small)
    }
}
