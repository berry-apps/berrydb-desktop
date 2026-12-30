import BerryDiagram
import BerryGraph
import SwiftUI

/// What is known of a relationship that no foreign key declares, and what a
/// person can do about it: look at the rows, say what it is, or hide it on
/// this one diagram.
struct DiagramRelationshipPanel: View {
    let state: DiagramTabState
    let relationships: DiagramRelationships
    let line: DiagramRelationship
    var schema: DiagramSchemaEditing?
    let onClose: () -> Void

    /// Of all that it says. It scrolls where the canvas is lower.
    @State private var height: CGFloat = 200

    var body: some View {
        ScrollView {
            content
                .padding(BerryTheme.Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: height)
        .diagramPanel()
        // As in the panel of the check, the key does not end what is read.
        .onExitCommand { if relationships.rows.open?.reading.isRunning != true { onClose() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private var title: String { DiagramText.columns(of: line, in: model) }
    private var model: DiagramModel { state.reading?.model ?? DiagramModel(tables: [], relationships: []) }
    private var subject: RelationshipSubject? { RelationshipSubject(line.constraint) }
    /// Nil where no decision can be kept.
    private var known: RelationshipDecisions? { state.reading?.decided?.decisions }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                Text(databaseText: title).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: BerryTheme.Space.sm)
                EvidenceLabel(mark: mark, text: mark == .notChecked ? L("Rows not checked") : mark.spoken).font(.caption).foregroundStyle(.secondary).fixedSize()
                Button(action: onClose) { Image(systemName: "xmark") }.buttonStyle(.plain).iconName(L("Close"))
            }
            Text(databaseText: DiagramText.sentences(on: line, in: model).joined(separator: " "))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let subject {
                RelationshipDecisionLine(subject: subject, known: known)
                RelationshipRowsView(place: .columns(subject), model: relationships.rows, read: { await state.rows(of: $0) }, readAt: state.reading?.readAt) {
                    if known != nil { RelationshipDecisionButtons(subject: subject, known: known, editor: relationships.editor) }
                    if !line.isConfirmed {
                        Button(L("Hide on This Diagram")) { state.hideLikely([line.id]) }.disabled(!state.canChange)
                    }
                }
            }
            if let schema {
                Button(L("Make Foreign Key…")) { schema.perform(.declareKey(line.id)) }
                    .disabled(schema.refusal != nil)
                    .help(schema.refusal ?? L("Make Foreign Key…"))
            }
        }
        .font(.callout)
    }

    /// About the rows. What a person said of the line stands below.
    private var mark: EvidenceMark {
        guard let subject, let check = relationships.rows.check(of: subject), check.withoutParent != nil else { return .notChecked }
        return check.evidence.mark
    }
}

extension View {
    /// What stands over a corner of the canvas and says something about the
    /// selected lines.
    func diagramPanel() -> some View {
        frame(maxWidth: 460, alignment: .leading)
            // No material: names of columns would show through the words.
            .background {
                RoundedRectangle(cornerRadius: BerryTheme.Radius.bento).fill(Color(nsColor: .windowBackgroundColor))
                    .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
            }
            .clipShape(RoundedRectangle(cornerRadius: BerryTheme.Radius.bento))
            .overlay { RoundedRectangle(cornerRadius: BerryTheme.Radius.bento).strokeBorder(.separator) }
            .padding(BerryTheme.Space.sm)
    }
}
