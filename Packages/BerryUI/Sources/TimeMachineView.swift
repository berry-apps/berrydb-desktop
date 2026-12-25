import BerryGraph
import BerryStore
import SwiftUI

/// Time Machine, the schema history: the recorded changes of the stored schema on the left,
/// and what the selected one did on the right, grouped by table or view, with
/// the old and the new value of everything that changed. Presentation only:
/// `SchemaHistoryModel` reads through the view model, in tasks, a page at a
/// time, never in `body`.
struct TimeMachineView: View {
    /// When the stored schema last changed; a new value reloads the marks.
    let graphChangedAt: Date?
    /// The change to open at, when the history was opened for one.
    let start: WorkspaceViewModel.TimelineStart?
    /// A change recorded before this instant came with the sample database.
    /// Nil for every other connection.
    let sampleBefore: Date?
    /// What is said while no change is recorded.
    let emptyText: String
    /// The action that opens an object in the sidebar, or nil when the
    /// object list of the connection does not hold it.
    let reveal: (SchemaChangeGroup.ID) -> (() -> Void)?
    let onClose: () -> Void

    @State private var model: SchemaHistoryModel

    init(
        graphChangedAt: Date?, start: WorkspaceViewModel.TimelineStart? = nil, sampleBefore: Date? = nil,
        emptyText: String = SchemaChangeText.emptyHistory,
        marks: @escaping @MainActor () async throws -> [SchemaChangeRecord],
        entries: @escaping @MainActor (Int64, String?) async throws -> SchemaHistoryModel.Page,
        reveal: @escaping (SchemaChangeGroup.ID) -> (() -> Void)?,
        onClose: @escaping () -> Void
    ) {
        self.graphChangedAt = graphChangedAt
        self.start = start
        self.sampleBefore = sampleBefore
        self.emptyText = emptyText
        self.reveal = reveal
        self.onClose = onClose
        _model = State(initialValue: SchemaHistoryModel(startID: start?.changeID, marks: marks, entries: entries))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Time Machine")).font(.headline)
                Spacer()
                Button(L("Close")) { onClose() }
            }
            .padding()
            Divider()
            content
        }
        .task(id: graphChangedAt) { await model.loadMarks() }
        .onChange(of: start) { _, start in model.open(at: start?.changeID) }
    }

    @ViewBuilder private var content: some View {
        switch model.marks {
        case .loading:
            ProgressView(L("Reading the recorded changes…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(reason):
            ContentUnavailableView {
                Label(L("The recorded changes could not be read"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason)
            } actions: {
                Button(L("Try Again")) { Task { await model.loadMarks() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .loaded(marks) where marks.isEmpty:
            ContentUnavailableView(
                L("No recorded changes yet"),
                systemImage: "clock.arrow.circlepath",
                description: Text(emptyText)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .loaded(marks):
            HStack(spacing: 0) {
                markPicker(marks)
                Divider()
                detail(marks)
            }
        }
    }

    private func isSample(_ mark: SchemaChangeRecord) -> Bool {
        sampleBefore.map { mark.at < $0 } ?? false
    }

    private func markPicker(_ marks: [SchemaChangeRecord]) -> some View {
        List(selection: $model.selectedID) {
            ForEach(marks, id: \.id) { mark in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: BerryTheme.Space.xs) {
                        Text(mark.at, format: .dateTime.year().month().day().hour().minute())
                            .font(.callout)
                        if isSample(mark) {
                            Text(L("Sample"))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                    Text(SchemaChangeText.summary(of: mark, isFirstRecord: mark.id == marks.last?.id && mark.addsOnly))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .tag(mark.id ?? 0)
            }
        }
        .accessibilityLabel(L("Recorded schema changes"))
        .frame(minWidth: 200, idealWidth: 240, maxWidth: 280)
    }

    @ViewBuilder private func detail(_ marks: [SchemaChangeRecord]) -> some View {
        if let detail = model.detail, let mark = marks.first(where: { $0.id == detail.markID }) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BerryTheme.Space.lg) {
                    if isSample(mark) {
                        note(L("Sample data: this change came with the sample database, to show what Time Machine records. Its details age out like those of any change; Reset Sample… records them again."))
                    }
                    if detail.isFirstRecord {
                        // What the first check found was there before it,
                        // so it is not listed as added.
                        note(SchemaChangeText.summary(of: mark, isFirstRecord: true))
                        note(L("Nothing earlier to compare against."))
                    }
                    ForEach(detail.groups.groups) { group in
                        changeGroup(group)
                    }
                    if detail.isLoading {
                        HStack(spacing: BerryTheme.Space.sm) {
                            ProgressView().controlSize(.small)
                            note(detail.groups.isEmpty ? L("Reading the changes…") : L("Reading more changes…"))
                        }
                        .accessibilityElement(children: .combine)
                    } else if let failure = detail.failure {
                        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                            note(L("The changes could not be read: \(failure)"))
                            Button(L("Try Again")) { model.loadDetail() }
                        }
                    } else if detail.groups.isEmpty, !detail.isFirstRecord {
                        // The mark counted something, so it never reads as a
                        // change of nothing: its versions are gone.
                        note(L("The details of this change are no longer kept."))
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ContentUnavailableView(
                L("Select a change"),
                systemImage: "sidebar.left",
                description: Text(L("Pick a date to see what changed."))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func tint(_ kind: SchemaChangeKind?) -> Color {
        switch kind {
        case .added: .green
        case .removed: .red
        case .changed: .orange
        case nil: .secondary
        }
    }

    private func changeGroup(_ group: SchemaChangeGroup) -> some View {
        let open = reveal(group.id)
        return VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            HStack(alignment: .firstTextBaseline) {
                Label {
                    Text(group.id.qualifiedName).font(.subheadline.weight(.semibold)).textSelection(.enabled)
                    Text(SchemaChangeText.caption(of: group)).font(.caption).foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: SchemaChangeText.symbol(group.change)).foregroundStyle(tint(group.change))
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    open?()
                } label: {
                    Label(L("Reveal"), systemImage: "arrow.right.circle")
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .disabled(open == nil)
                .help(open == nil ? L("Not in the object list of this connection.") : L("Show in the sidebar"))
                .accessibilityLabel(L("Reveal \(group.id.qualifiedName)"))
            }
            ForEach(group.rows) { row in
                changeRow(row)
            }
        }
        .bentoCard()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func changeRow(_ row: SchemaChangeRow) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                if let name = SchemaChangeText.name(of: row) {
                    HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                        Text(name).font(.callout.monospaced()).textSelection(.enabled)
                        Text(SchemaChangeText.caption(of: row)).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(SchemaChangeText.caption(of: row)).font(.callout)
                }
                if !row.attributes.isEmpty {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.sm, verticalSpacing: 2) {
                        ForEach(Array(row.attributes.enumerated()), id: \.offset) { _, attribute in
                            GridRow {
                                Text(SchemaChangeText.name(of: attribute.name)).foregroundStyle(.secondary)
                                Text(SchemaChangeText.value(attribute.before)).strikethrough().monospaced().textSelection(.enabled)
                                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                                Text(SchemaChangeText.value(attribute.after)).monospaced().textSelection(.enabled)
                            }
                        }
                    }
                    .font(.callout)
                    .padding(.top, 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: SchemaChangeText.symbol(row.kind)).foregroundStyle(tint(row.kind))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SchemaChangeText.spoken(row))
    }
}
