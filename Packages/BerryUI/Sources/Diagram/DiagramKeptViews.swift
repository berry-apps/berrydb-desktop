import BerryDiagram
import BerryStore
import SwiftUI

/// What is being written in a sheet of a kept diagram.
enum DiagramDraft: Identifiable {
    case note(DiagramBoard.Note)
    case area(DiagramBoard.Area)

    var id: UUID {
        switch self {
        case .note(let note): note.id
        case .area(let area): area.id
        }
    }
}

struct DiagramDraftSheet: View {
    let state: DiagramTabState
    @State var draft: DiagramDraft
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isWriting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch draft {
            case .note(let note):
                Text(L("Note")).font(.headline)
                TextEditor(text: Binding { note.text } set: {
                    var note = note
                    note.text = String($0.prefix(Self.longestNote))
                    draft = .note(note)
                })
                .font(.body)
                .focused($isWriting)
                .frame(height: 140)
                .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.separator) }
                .accessibilityLabel(L("Note"))
                Text(verbatim: L("**bold**, *italic*, `code`, [link](https://example.com), - list"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .area(let area):
                Text(L("Group")).font(.headline)
                TextField(L("Name"), text: Binding { area.title } set: {
                    var area = area
                    area.title = $0
                    draft = .area(area)
                })
                .focused($isWriting)
                .onSubmit(save)
                DiagramAreaColors(selected: area.color) {
                    var area = area
                    area.color = $0
                    draft = .area(area)
                }
            }
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Save"), action: save).keyboardShortcut(isNote ? KeyboardShortcut(.return, modifiers: .command) : .defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { isWriting = true }
    }

    /// Far more than a card for it has room for.
    private static let longestNote = 4000

    private var isNote: Bool { if case .note = draft { true } else { false } }

    private func save() {
        switch draft {
        case .note(let note): state.put(note)
        case .area(let area): state.edit(focus: .area(area.id)) { $0.add(area) }
        }
        dismiss()
    }
}

private struct DiagramAreaColors: View {
    let selected: Int
    let onSelect: (Int) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette: DiagramPalette = colorScheme == .dark ? .dark : .light
        let names = [L("Blue"), L("Teal"), L("Green"), L("Olive"), L("Orange"), L("Red"), L("Purple"), L("Gray")]
        HStack(spacing: 8) {
            ForEach(palette.groups.indices, id: \.self) { index in
                let name: String = names[index % names.count]
                Button { onSelect(index) } label: { swatch(palette.groups[index], isSelected: index == selected) }
                    .buttonStyle(.plain)
                    .help(name)
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(index == selected ? .isSelected : [])
            }
        }
    }

    private func swatch(_ color: DiagramColor, isSelected: Bool) -> some View {
        let mark: Color = colorScheme == .dark ? .black : .white
        return Circle().fill(Color(nsColor: color.nsColor)).frame(width: 20, height: 20)
            .overlay { if isSelected { Image(systemName: "checkmark").accessibilityHidden(true).font(.caption.bold()).foregroundStyle(mark) } }
    }
}

/// The kept diagrams of the connection in the sidebar.
struct SavedDiagramRows: View {
    let viewModel: WorkspaceViewModel
    @State private var renamed: SavedDiagramItem?
    @State private var deleted: SavedDiagramItem?
    @State private var name = ""

    var body: some View {
        ForEach(viewModel.savedDiagrams) { diagram in
            Button { viewModel.openSavedDiagram(diagram.id) } label: {
                HStack(spacing: 6) {
                    Image(systemName: DiagramText.systemImage).accessibilityHidden(true)
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).frame(width: 18)
                    Text(verbatim: diagram.name).font(BerryTheme.Typeface.sidebarRow).lineLimit(1).layoutPriority(1)
                    Spacer(minLength: 4)
                    if diagram.database != viewModel.sessionDatabase {
                        Text(verbatim: diagram.database).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(diagram.name + " · " + diagram.database)
            .contextMenu {
                Button(L("Open Diagram")) { viewModel.openSavedDiagram(diagram.id) }
                Button(L("Rename…")) { (name, renamed) = (diagram.name, diagram) }
                Button(L("Duplicate")) { viewModel.duplicateDiagram(diagram) }
                Divider()
                Button(L("Delete…"), role: .destructive) { deleted = diagram }
            }
        }
        .alert(L("Rename Diagram"), isPresented: Binding { renamed != nil } set: { if !$0 { renamed = nil } }, presenting: renamed) { diagram in
            TextField(L("Name"), text: $name)
            Button(L("Rename")) { viewModel.renameDiagram(diagram.id, to: name) }
            Button(L("Cancel"), role: .cancel) {}
        }
        .alert(
            DiagramText.deleting(deleted?.name ?? ""), isPresented: Binding { deleted != nil } set: { if !$0 { deleted = nil } }, presenting: deleted
        ) { diagram in
            Button(L("Delete"), role: .destructive) { viewModel.deleteDiagram(diagram.id) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(L("Its arrangement, groups and notes are lost. The tables in the database are not changed."))
        }
    }
}

extension DiagramText {
    static func deleting(_ name: String, bundle: Bundle = berryModuleBundle) -> String { localized("Delete the diagram “\(name)”?", bundle) }
}
