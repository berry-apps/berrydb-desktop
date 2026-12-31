import SwiftUI

/// What a person can put in the toolbar: a command, or a whole group of the
/// Database menu.
enum ToolbarButton: Identifiable {
    case tool(WorkspaceTool)
    case group(WorkspaceToolGroup, [[WorkspaceTool]])

    /// Where a button stands. The order a person chose holds within each.
    enum Zone: Int, CaseIterable {
        case commands, groups, trailing
    }

    var id: String {
        switch self {
        case .tool(let tool): tool.id
        case .group(let group, _): Self.id(of: group)
        }
    }

    var name: String {
        switch self {
        case .tool(let tool): tool.name
        case .group(let group, _): group.title
        }
    }

    var systemImage: String {
        switch self {
        case .tool(let tool): tool.systemImage
        case .group(let group, _): group.systemImage
        }
    }

    var zone: Zone {
        switch self {
        case .group: .groups
        case .tool(let tool): ["ai_assistant", "insights", "graph_explorer", "timeline", "license"].contains(tool.id) ? .trailing : .commands
        }
    }

    static func id(of group: WorkspaceToolGroup) -> String { "group.\(group.rawValue)" }
}

/// The buttons of the toolbar, the same in every window.
///
/// SwiftUI has a customizable toolbar of its own, `toolbar(id:content:)`. On
/// macOS 27.3 it puts back a button that was taken out as soon as the content
/// changes after a relaunch, so the choice is kept here.
@MainActor
struct ToolbarButtons {
    static let standard = ["new_sql_tab", "history", "saved_queries", "new_table"]
        + WorkspaceToolGroup.allCases.map(ToolbarButton.id(of:))
        + ["ai_assistant", "insights", "graph_explorer", "timeline", "license"]

    /// Also ids that this version has no button for. They stay, for the
    /// version that has it.
    private(set) var ids: [String]
    let all: [ToolbarButton]

    /// - Parameter stored: nil until somebody chooses, an empty text for no
    ///   button at all.
    init(stored: String?, _ actions: WorkspaceMenuActions? = nil) {
        let groups = WorkspaceTools.groups(actions)
        all = WorkspaceTools.general(actions).map(ToolbarButton.tool)
            + groups.map { .group($0.group, $0.sections) }
            + groups.flatMap { $0.sections.joined() }.map(ToolbarButton.tool)
        var seen: Set<String> = []
        ids = (stored?.split(separator: ",").map(String.init) ?? Self.standard).filter { seen.insert($0).inserted }
    }

    /// Nil for the standard, so that a button a later version adds to that
    /// comes to everybody who has not chosen.
    var stored: String? { ids == Self.standard ? nil : ids.joined(separator: ",") }

    var shown: [ToolbarButton] {
        let known = Dictionary(all.map { ($0.id, $0) }) { first, _ in first }
        let chosen = ids.compactMap { known[$0] }
        return ToolbarButton.Zone.allCases.flatMap { zone in chosen.filter { $0.zone == zone } }
    }

    func shown(in zone: ToolbarButton.Zone) -> [ToolbarButton] { shown.filter { $0.zone == zone } }

    /// What the buttons take up with their names, beside the title of the
    /// window and the marks of the connection. The space around a name was measured on macOS 27.3; where it is
    /// larger, the last buttons go into the overflow menu.
    var widthWithNames: CGFloat {
        let font = NSFont.systemFont(ofSize: IconOrTitledLabelStyle.titleSize, weight: .medium)
        return shown.reduce(340) { width, button in
            let name = (button.name as NSString).size(withAttributes: [.font: font]).width
            return width + name + (button.zone == .groups ? 56 : 38)
        }
    }

    /// Those of the buttons that are a command.
    var tools: [WorkspaceTool] { shown.compactMap { if case .tool(let tool) = $0 { tool } else { nil } } }

    /// The commands that ⌥⌘1 to ⌥⌘9 run, in the order of the toolbar.
    var numbered: [WorkspaceTool] { Array(tools.prefix(9)) }

    /// Nil for one that a person has given to another command.
    static func shortcut(_ number: Int) -> StoredShortcut? {
        let shortcut = StoredShortcut(key: String(number), modifiers: ["cmd", "opt"])
        return ShortcutStore.shared.isTaken(shortcut) ? nil : shortcut
    }

    /// The keys of a button, as Settings and its tooltip show them.
    func keys(of id: String) -> String? {
        numbered.firstIndex { $0.id == id }.flatMap { Self.shortcut($0 + 1)?.display }
    }

    mutating func add(_ id: String) {
        if !ids.contains(id) { ids.append(id) }
    }

    mutating func remove(_ id: String) { ids.removeAll { $0 == id } }

    /// - Parameter offsets: places in `shown`.
    mutating func move(_ offsets: IndexSet, to place: Int) {
        var moved = shown.map(\.id)
        let unknown = ids.filter { !moved.contains($0) }
        moved.move(fromOffsets: offsets, toOffset: place)
        ids = moved + unknown
        ids = shown.map(\.id) + unknown
    }

    /// Whether `id` can go one place up or down among those of its zone.
    func canMove(_ id: String, by step: Int) -> Bool {
        let shown = shown
        guard let place = shown.firstIndex(where: { $0.id == id }), shown.indices.contains(place + step) else { return false }
        return shown[place].zone == shown[place + step].zone
    }

    mutating func move(_ id: String, by step: Int) {
        guard canMove(id, by: step), let place = shown.firstIndex(where: { $0.id == id }) else { return }
        move(IndexSet(integer: place), to: step > 0 ? place + 2 : place - 1)
    }
}

/// Opens the pane of Settings where the buttons are chosen.
struct CustomizeToolbarButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button(L("Customize Toolbar…")) {
            SettingsPlace.shared.pane = .toolbar
            openSettings()
        }
    }
}

/// The chosen commands in the menu bar, with a number each. The toolbar can
/// hide a button in a narrow window, and this is how the keyboard reaches it.
struct ToolbarMenu: View {
    let actions: WorkspaceMenuActions?
    @AppStorage(AppPreference.toolbarButtons) private var stored: String?
    @AppStorage(ShortcutStore.revisionKey) private var shortcutsRev = 0

    var body: some View {
        _ = shortcutsRev // Another command may have taken one of the keys.
        return Menu(L("Toolbar")) {
            ForEach(Array(ToolbarButtons(stored: stored, actions).numbered.enumerated()), id: \.element.id) { place, tool in
                Button(tool.title, action: tool.perform)
                    .keyboardShortcut(ToolbarButtons.shortcut(place + 1)?.keyboardShortcut)
                    .disabled(!tool.isEnabled)
            }
            Divider()
            CustomizeToolbarButton()
        }
    }
}

/// The pane of Settings that chooses the buttons and their order.
struct ToolbarSettingsView: View {
    @AppStorage(AppPreference.toolbarButtons) private var stored: String?
    @AppStorage(ShortcutStore.revisionKey) private var shortcutsRev = 0

    var body: some View {
        _ = shortcutsRev
        let buttons = ToolbarButtons(stored: stored)
        let general = Set(WorkspaceTools.general(nil).map(\.id)), groups = WorkspaceTools.groups(nil)
        return VStack(alignment: .leading, spacing: 10) {
            Text(L("Toolbar")).font(.headline)
            SettingsNote(L("Keep the buttons you use most. What you leave out stays in the menus. The first nine commands also run with ⌥⌘1 to ⌥⌘9. Names are shown where all buttons fit with them."))
            List {
                Section(L("In the Toolbar")) {
                    if buttons.shown.isEmpty { Text(L("No buttons")).foregroundStyle(.secondary) }
                    ForEach(buttons.shown) { chosenRow($0, buttons) }
                        .onMove { offsets, place in change { $0.move(offsets, to: place) } }
                }
                offered(L("Whole Groups"), buttons) { $0.zone == .groups }
                offered(L("General"), buttons) { general.contains($0.id) }
                ForEach(groups, id: \.group) { group, sections in
                    let ids = Set(sections.joined().map(\.id))
                    offered(group.title, buttons) { ids.contains($0.id) }
                }
            }
            HStack {
                Spacer()
                Button(L("Use Standard Buttons")) { stored = nil }.disabled(stored == nil)
            }
        }
        .padding(16)
        .frame(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height)
    }

    private func change(_ work: (inout ToolbarButtons) -> Void) {
        var buttons = ToolbarButtons(stored: stored)
        work(&buttons)
        stored = buttons.stored
    }

    @ViewBuilder
    private func offered(_ title: String, _ buttons: ToolbarButtons, _ belongs: (ToolbarButton) -> Bool) -> some View {
        let rest = buttons.all.filter { belongs($0) && !buttons.ids.contains($0.id) }
        if !rest.isEmpty {
            Section(title) {
                ForEach(rest) { button in
                    row(button) {
                        Button { change { $0.add(button.id) } } label: { Image(systemName: "plus.circle") }
                            .iconName(L("Add to Toolbar"), spoken: L("Add “\(button.name)” to the toolbar"))
                    }
                }
            }
        }
    }

    private func chosenRow(_ button: ToolbarButton, _ buttons: ToolbarButtons) -> some View {
        row(button, keys: buttons.keys(of: button.id)) {
            Button { change { $0.remove(button.id) } } label: { Image(systemName: "minus.circle") }
                .iconName(L("Remove from Toolbar"), spoken: L("Remove “\(button.name)” from the toolbar"))
        }
        // Dragging needs a pointer.
        .contextMenu { moves(button, buttons) }
        .accessibilityActions { moves(button, buttons) }
    }

    @ViewBuilder
    private func moves(_ button: ToolbarButton, _ buttons: ToolbarButtons) -> some View {
        Button(L("Move Up")) { change { $0.move(button.id, by: -1) } }.disabled(!buttons.canMove(button.id, by: -1))
        Button(L("Move Down")) { change { $0.move(button.id, by: 1) } }.disabled(!buttons.canMove(button.id, by: 1))
    }

    private func row(_ button: ToolbarButton, keys: String? = nil, @ViewBuilder _ control: () -> some View) -> some View {
        HStack(spacing: BerryTheme.Space.sm) {
            Image(systemName: button.systemImage).frame(width: 22).accessibilityHidden(true)
            Text(verbatim: button.name)
            if button.zone == .groups {
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary).accessibilityLabel(L("Menu"))
            }
            Spacer(minLength: 0)
            if let keys { Text(verbatim: keys).font(.caption).foregroundStyle(.secondary) }
            control().buttonStyle(.borderless)
        }
    }
}
