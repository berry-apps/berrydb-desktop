import BerryKeyValueKit
import SwiftUI

/// The keys of a Redis connection and the value of the selected one. There
/// are no collections and no tabs: one flat key space has nothing to open
/// side by side. The key list comes from `SCAN`, never `KEYS`.
struct KeyValueBrowserView: View {
    let model: KeyBrowserModel

    @Environment(\.isReadOnlyConnection) private var isReadOnly
    @State private var showNewKeySheet = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                KeyListView(model: model)
                    .frame(minWidth: 260, idealWidth: 360, maxHeight: .infinity)
                valueDetail
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
            .scrollsSideways(under: 600)
            .disabled(model.isSwitchingDatabase)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task { await model.scanIfNew() }
        .sheet(isPresented: $showNewKeySheet) {
            NewKeyValueSheet(
                onCreate: { await model.create($0) },
                onClose: { showNewKeySheet = false }
            )
        }
    }

    private var header: some View {
        KeyValueToolbarLayout {
            databasePicker
            scanControls.disabled(model.isSwitchingDatabase)
            newKeyButton.disabled(model.isSwitchingDatabase)
        }
        .padding(10)
    }

    private var databasePicker: some View {
        HStack {
            if model.capabilities.numberedDatabases {
                Picker(L("Database"), selection: Binding(
                    get: { model.database },
                    set: { next in Task { await model.switchDatabase(to: next) } }
                )) {
                    ForEach(0..<16) { index in
                        Text(verbatim: "DB \(index)").tag(index)
                    }
                }
                .labelsHidden()
                .accessibilityLabel(L("Database"))
                .frame(width: 100)
                .disabled(model.isSwitchingDatabase)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var scanControls: some View {
        HStack {
            TextField(L("Pattern (e.g. user:*)"), text: Bindable(model).pattern)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 120, idealWidth: 220, maxWidth: 220)
                .onSubmit { Task { await model.startScan() } }
            Button {
                Task { await model.startScan() }
            } label: {
                Label(L("Scan"), systemImage: "arrow.clockwise")
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var newKeyButton: some View {
        if model.capabilities.write {
            Button { showNewKeySheet = true } label: {
                Label(L("New Key…"), systemImage: "plus")
            }
            .fixedSize()
            .startsWrite()
        }
    }

    @ViewBuilder
    private var valueDetail: some View {
        if let selected = model.selected {
            KeyValueDetailView(model: selected, canWrite: model.capabilities.write && !isReadOnly).id(selected.id)
        } else if case .folder(let folder) = model.selection {
            ContentUnavailableView(
                folder.rowText, systemImage: "folder", description: Text(L("Open the folder to see its keys"))
            )
        } else {
            ContentUnavailableView(
                L("Select a key"),
                systemImage: "memorychip",
                description: Text(L("Pick a key from the list to see its value"))
            )
        }
    }
}

struct KeyValueTypeBadge: View {
    let type: KeyValueType

    var body: some View {
        Text(verbatim: type.name)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
            .fixedSize()
            .help(type == .unknown ? L("The server did not tell the type of this key.") : type.name)
            .accessibilityLabel(type == .unknown ? L("The server did not tell the type of this key.") : type.name)
    }
}

/// Reflows one set of controls so resizing preserves the pattern field and its editor.
private struct KeyValueToolbarLayout: Layout {
    private let spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let width = proposal.width ?? sizes.reduce(0) { $0 + $1.width } + spacing * 2
        let wraps = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1)) > width
        let firstHeight = max(sizes.first?.height ?? 0, sizes.count > 2 ? sizes[2].height : 0)
        return CGSize(width: width, height: wraps
            ? firstHeight + spacing + (sizes.count > 1 ? sizes[1].height : 0)
            : sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count >= 2 else { return }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let wraps = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(sizes.count - 1) > bounds.width
        let firstHeight = max(sizes[0].height, sizes.count > 2 ? sizes[2].height : 0)
        let height = wraps ? firstHeight : sizes.map(\.height).max() ?? 0
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + height / 2),
                          anchor: .leading, proposal: ProposedViewSize(sizes[0]))
        subviews[1].place(at: CGPoint(
            x: wraps ? bounds.minX : bounds.minX + sizes[0].width + spacing,
            y: wraps ? bounds.minY + firstHeight + spacing : bounds.minY + height / 2
        ), anchor: wraps ? .topLeading : .leading,
           proposal: ProposedViewSize(width: min(sizes[1].width, bounds.width), height: sizes[1].height))
        if subviews.count > 2 {
            subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.minY + height / 2),
                              anchor: .trailing, proposal: ProposedViewSize(sizes[2]))
        }
    }
}
