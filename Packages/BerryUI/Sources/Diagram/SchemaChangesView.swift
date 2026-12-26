import AppKit
import BerryCore
import BerryDiagram
import SwiftUI

/// The plan of a database, with what a diagram does with it.
struct SchemaChanges {
    let edits: SchemaEdits
    let onReview: () -> Void
    let onTakeBack: (PlannedTable) -> Void
    /// Goes on with a table that changed on the server, with the plan or
    /// without.
    let onSettle: (SchemaConflict, Bool) -> Void
}

/// Says that changes are planned and not in the database, whatever part of a
/// diagram is on the screen.
struct SchemaChangesBar: View {
    let changes: SchemaChanges
    let tables: [PlannedTable]
    @Binding var isListShown: Bool

    private var edits: SchemaEdits { changes.edits }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            WrappingBar(spacing: 8) {
                if !tables.isEmpty {
                    Label(Self.summary(of: tables), systemImage: "pencil.and.list.clipboard")
                    Button(isListShown ? L("Hide Changes") : L("Show Changes")) { isListShown.toggle() }
                    Button(L("Review Changes…"), action: changes.onReview)
                        .buttonStyle(.borderedProminent)
                        .disabled(edits.isChecking || edits.reading != nil || !edits.allowsReview(of: tables))
                        .accessibilityHint(L("Shows the SQL before anything is saved."))
                        .startsWrite()
                }
                if edits.isChecking { ProgressView().controlSize(.small).accessibilityLabel(L("Reading the tables again")) }
                if edits.isReadingSlow, let reading = edits.reading {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(reading.total > 1 ? L("Reading table \(reading.done + 1) of \(reading.total)…") : L("Reading the table…")).monospacedDigit()
                    Button(L("Stop")) { edits.stopReading() }
                }
            }
            if let reason = Self.reason(in: tables, of: edits) {
                Text(verbatim: reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let failure = edits.failure {
                Label(failure, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .onChange(of: Self.summary(of: tables)) { _, summary in if !tables.isEmpty { NSAccessibility.announce(summary) } }
        .onChange(of: edits.isReadingSlow) { _, isSlow in if isSlow { NSAccessibility.announce(L("Reading the table…")) } }
        .onChange(of: edits.failure) { _, failure in if let failure { NSAccessibility.announce(failure) } }
    }

    static func summary(of tables: [PlannedTable]) -> String {
        let count = tables.reduce(0) { $0 + max($1.edits.count, $1.blocked.count) }
        return count == 1 ? L("1 change is planned. It is not in the database yet.") : L("\(count) changes are planned. None is in the database yet.")
    }

    /// Why the review is not to be had. Nil when it is.
    static func reason(in tables: [PlannedTable], of edits: SchemaEdits) -> String? {
        guard !tables.isEmpty, !edits.allowsReview(of: tables) else { return nil }
        if tables.contains(where: { !$0.blocked.isEmpty || !$0.errors.isEmpty }) {
            return L("Nothing can be applied while the list has a change that cannot be made.")
        }
        return L("Confirm in the list what is deleted or converted. Then the changes can be reviewed.")
    }
}

/// Every planned change by table, also of tables that are not on the diagram.
struct SchemaChangesList: View {
    let changes: SchemaChanges
    let tables: [PlannedTable]
    let onShow: (PlannedTable) -> Void

    private var edits: SchemaEdits { changes.edits }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                // In a stack of their own: a conflict has the id of its table,
                // and a lazy stack that holds one id twice leaves the second
                // row blank, here the changes that the choice is about.
                if !edits.conflicts.isEmpty {
                    VStack(spacing: 12) {
                        ForEach(edits.conflicts) { conflict in
                            SchemaConflictRow(conflict: conflict) { changes.onSettle(conflict, $0) }
                        }
                    }
                }
                ForEach(tables) { table in
                    PlannedTableRow(table: table, edits: edits, onShow: { onShow(table) }, onTakeBack: { changes.onTakeBack(table) })
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.background)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Planned changes"))
    }
}

private struct PlannedTableRow: View {
    let table: PlannedTable
    let edits: SchemaEdits
    let onShow: () -> Void
    let onTakeBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button(action: onShow) {
                    Text(verbatim: table.name.isEmpty ? L("Table without a name") : table.name)
                        .font(.callout.weight(.semibold))
                        .strikethrough(table.isRemoved)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help(L("Show on the diagram"))
                Spacer(minLength: 4)
                Button(L("Take All Back"), action: onTakeBack)
                    .accessibilityLabel(L("Take back all changes of \(table.name)"))
            }
            ForEach(table.edits) { edit in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    PlanSign(mark: DiagramMark(edit.kind))
                    Text(verbatim: plannedEditText(edit)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if table.edits.count > 1 { takeBack(edit) }
                }
            }
            ForEach(table.errors, id: \.self) { problem(designErrorMessage($0)) }
            ForEach(table.blocked) { edit in
                BlockedEditRow(message: blockedEditMessage(edit)) { edits.change { $0 = $0.taking(back: edit, of: table.id, from: $1) } }
            }
            confirmations
        }
        .font(.caption)
        .controlSize(.small)
    }

    private func takeBack(_ edit: DesignEdit) -> some View {
        Button { edits.change { $0 = $0.taking(back: edit, of: table.id, from: $1) } } label: { Image(systemName: "arrow.uturn.backward") }
            .buttonStyle(.borderless)
            .iconName(L("Take Back"), spoken: L("Take back: \(plannedEditText(edit))"))
    }

    private func problem(_ text: String) -> some View {
        Label(text, systemImage: "nosign").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: What has to be confirmed by name

    @ViewBuilder
    private var confirmations: some View {
        if table.isRemoved {
            Toggle(isOn: Binding { edits.acknowledged.contains(table.id) } set: { edits.acknowledge(table.id, $0) }) {
                Text(L("Delete table \"\(table.name)\" and all of its rows"))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)
        }
        ForEach(table.review.droppedColumns, id: \.self) { column in
            tick(L("Delete column \"\(column)\" and its data"), .red, dropTick(column))
            ForEach(table.review.notes(ofRemoving: column), id: \.self) { note in
                Text(verbatim: note).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).padding(.leading, 20)
            }
        }
        ForEach(table.review.convertedColumns, id: \.self) { column in
            tick(L("Convert the values of column \"\(column)\""), .orange, conversionTick(column))
        }
    }

    private func dropTick(_ column: String) -> Binding<Bool> {
        let draft = table.draft
        return Binding(
            get: { draft.acknowledgedDrops.contains(column) },
            set: { isOn in
                if isOn { draft.acknowledgedDrops.insert(column) } else { draft.acknowledgedDrops.remove(column) }
            }
        )
    }

    private func conversionTick(_ column: String) -> Binding<Bool> {
        let draft = table.draft
        return Binding(
            get: { draft.acknowledgedConversions.contains(column) },
            set: { isOn in
                if isOn { draft.acknowledgedConversions.insert(column) } else { draft.acknowledgedConversions.remove(column) }
            }
        )
    }

    private func tick(_ text: String, _ color: Color, _ isTicked: Binding<Bool>) -> some View {
        Toggle(isOn: isTicked) {
            Text(verbatim: text).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.checkbox)
    }

}

/// The sign of the diagram for a planned change, in a list. The three differ
/// in shape too. What it means is part of the text that is read out.
struct PlanSign: View {
    let mark: DiagramMark

    var body: some View {
        Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
    }

    private var symbol: String {
        switch mark {
        case .added: "plus.circle.fill"
        case .changed: "smallcircle.filled.circle"
        case .removed: "minus.circle.fill"
        }
    }

    private var color: Color {
        switch mark {
        case .added: .green
        case .changed: .orange
        case .removed: .red
        }
    }
}

/// A table that is different on the server from what the plan was made for.
private struct SchemaConflictRow: View {
    let conflict: SchemaConflict
    let onSettle: (_ keepsPlan: Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(schemaConflictText(conflict), systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            if case .changed(let edits) = conflict.kind {
                ForEach(edits) { Text(verbatim: "• " + plannedEditText($0)).fixedSize(horizontal: false, vertical: true) }
            }
            HStack {
                if conflict.kind != .missing {
                    Button(L("Keep My Changes")) { onSettle(true) }
                        .help(L("Goes on from the table as it is now, with what is planned for it"))
                }
                Button(L("Drop My Changes")) { onSettle(false) }
                    .help(L("Takes back everything that is planned for this table"))
            }
        }
        .font(.caption)
        .controlSize(.small)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.orange) }
    }
}

/// One planned change in words.
func plannedEditText(_ edit: DesignEdit, bundle: Bundle = berryModuleBundle) -> String {
    func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
    let name = edit.name
    let former = edit.formerName.flatMap { $0 == name || $0.isEmpty ? nil : $0 }
    switch (edit.subject, edit.kind) {
    case (.table, .added): return text("New table")
    case (.table, .changed): return former.map { text("Table renamed from \"\($0)\"") } ?? text("Table changed")
    case (.table, .removed): return text("Table removed")
    case (.column, .added): return text("New column \"\(name)\"")
    case (.column, .changed): return former.map { text("Column \"\($0)\" renamed to \"\(name)\"") } ?? text("Column \"\(name)\" changed")
    case (.column, .removed): return text("Column \"\(name)\" removed")
    case (.index, .added): return text("New index \"\(name)\"")
    case (.index, .changed): return former.map { text("Index \"\($0)\" renamed to \"\(name)\"") } ?? text("Index \"\(name)\" changed")
    case (.index, .removed): return text("Index \"\(name)\" removed")
    case (.foreignKey, .added): return text("New foreign key on \"\(name)\"")
    case (.foreignKey, .changed): return text("Foreign key on \"\(name)\" changed")
    case (.foreignKey, .removed): return text("Foreign key on \"\(name)\" removed")
    case (.check, .added): return text("New check \"\(name)\"")
    case (.check, .changed): return former.map { text("Check \"\($0)\" renamed to \"\(name)\"") } ?? text("Check \"\(name)\" changed")
    case (.check, .removed): return text("Check \"\(name)\" removed")
    case (.primaryKey, _): return text("Primary key changed")
    }
}

func schemaConflictText(_ conflict: SchemaConflict, bundle: Bundle = berryModuleBundle) -> String {
    func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
    let name = conflict.name
    switch conflict.kind {
    case .changed(let edits):
        return edits.isEmpty
            ? text("The table \"\(name)\" was changed in the database since the plan was made, in something that is not shown here.")
            : text("The table \"\(name)\" was changed in the database since the plan was made:")
    case .missing: return text("The table \"\(name)\" is not in the database any more.")
    case .exists: return text("A table \"\(name)\" is in the database by now.")
    case .referredTo(let tables):
        let list = tables.joined(separator: ", ")
        return text("The table \"\(name)\" is to be removed, and foreign keys of these tables refer to it by now: \(list). Keeping the changes removes the keys too.")
    }
}
