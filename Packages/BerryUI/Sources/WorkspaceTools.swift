import SwiftUI

/// The groups of the Database menu. Each is also a button of the toolbar that
/// opens the same list.
public enum WorkspaceToolGroup: String, CaseIterable, Identifiable, Sendable {
    case documentation, search, compare, server, transfer

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .documentation: L("Documentation")
        case .search: L("Search")
        case .compare: L("Compare")
        case .server: L("Server")
        case .transfer: L("Import and Backup")
        }
    }

    var systemImage: String {
        switch self {
        case .documentation: "doc.text"
        case .search: "magnifyingglass"
        case .compare: "square.split.2x1"
        case .server: "server.rack"
        case .transfer: "externaldrive"
        }
    }
}

/// A command on the open connection. The Database menu, the toolbar and
/// Settings all take it from `WorkspaceTools`, so that they name it alike and
/// offer it under the same conditions.
struct WorkspaceTool: Identifiable {
    /// The one of the Command Palette where that has the command too. It is
    /// stored with the buttons a person chose, so it never changes.
    let id: String
    /// As a menu shows it, with the dots of a command that asks something.
    let title: String
    let systemImage: String
    let isEnabled: Bool
    var startsWrite = false
    var shortcut: KeyboardShortcut?
    let perform: () -> Void

    var name: String { title.hasSuffix("…") ? String(title.dropLast()) : title }
}

/// Every command is always there and inactive where it cannot run, so that
/// it keeps its place in the menus.
@MainActor
enum WorkspaceTools {
    /// - Parameter actions: nil while no workspace is in front, and nothing
    ///   can run then.
    /// - Returns: the commands of `group`, in the parts that a line divides.
    static func sections(of group: WorkspaceToolGroup, _ actions: WorkspaceMenuActions?) -> [[WorkspaceTool]] {
        let screens = WorkspaceScreens.listed(in: .database).filter { $0.group == group }.map { tool($0, actions) }
        let canWrite = actions?.hasSession == true && actions?.canWrite == true
        let sections = switch group {
        case .documentation:
            [screens, [
                tool("export_names", L("Export Names and Descriptions…"), "square.and.arrow.up", actions?.annotations?.export),
                tool("import_names", L("Import Names and Descriptions…"), "square.and.arrow.down.on.square", actions?.annotations?.importFile),
                tool("unattached_names", L("Names without a Place…"), "questionmark.square.dashed", actions?.annotations?.showUnattached),
            ]]
        case .search:
            [screens]
        case .compare:
            [[
                tool("compare_schemas", L("Compare Schemas…"), WorkspaceToolKind.compareSchemas.systemImage, if: actions?.hasSession, actions?.compareSchemas),
            ] + screens]
        case .server:
            [[
                tool("processes", L("Processes"), WorkspaceToolKind.processes.systemImage, if: actions?.processListSupported, actions?.showProcesses),
                tool("costly_statements", L("Costly Statements"), WorkspaceToolKind.statements.systemImage, actions?.showStatements),
                tool("users", L("Users"), WorkspaceToolKind.users.systemImage, if: actions?.userManagementSupported, actions?.showUsers),
            ] + screens]
        case .transfer:
            [[
                tool("import_csv", L("Import CSV…"), WorkspaceToolKind.importCSV.systemImage, if: actions?.canImport, writes: true, actions?.importCSV),
                tool(
                    "import_sql", L("Import SQL File…"), "square.and.arrow.down.on.square.fill", if: canWrite, writes: true,
                    shortcut: KeyboardShortcut("i", modifiers: [.command, .option]), actions?.importSQL
                ),
            ], [
                tool("backup", L("Backup…"), WorkspaceToolKind.backup.systemImage, if: actions?.hasAnySession, actions?.backup),
                tool(
                    "restore", L("Restore Database from File…"), "externaldrive.badge.checkmark",
                    if: actions?.hasAnySession == true && actions?.canWrite == true, writes: true, actions?.restoreDump
                ),
            ] + screens]
        }
        return sections.filter { !$0.isEmpty }
    }

    /// The commands that are in no group.
    static func general(_ actions: WorkspaceMenuActions?) -> [WorkspaceTool] {
        let hasSession = actions?.hasSession, hasAny = actions?.hasAnySession
        let hasIntelligence = actions?.hasSession == true && actions?.hasIntelligence == true
        let new = if let newCollection = actions?.newCollection {
            tool("new_table", L("New Collection…"), "folder.badge.plus", if: actions?.canWrite, writes: true, newCollection)
        } else {
            tool(
                "new_table", L("New Table…"), WorkspaceToolKind.newTable.systemImage,
                if: hasSession == true && actions?.canWrite == true, writes: true, actions?.newTable
            )
        }
        return [
            tool("new_sql_tab", L("New SQL Tab"), "plus.square.on.square", if: actions?.canOpenQueryTab, shortcut: shortcut(.newSQLTab), actions?.newSQLTab),
            tool("history", L("History"), WorkspaceToolKind.history.systemImage, if: hasAny, shortcut: shortcut(.history), actions?.showHistory),
            tool("saved_queries", L("Saved Queries"), WorkspaceToolKind.savedQueries.systemImage, if: hasAny, shortcut: shortcut(.savedQueries), actions?.showSavedQueries),
            tool("artifacts", L("Artifacts"), WorkspaceToolKind.artifacts.systemImage, if: hasAny, actions?.showArtifacts),
            new,
            tool("go_to_table", L("Go to Table…"), "arrow.right.square", if: hasAny, shortcut: shortcut(.goToTable), actions?.goToTable),
            tool("open_another_database", L("Open Another Database…"), "cylinder.split.1x2", actions?.openDatabaseList),
            tool("open_diagram", L("Open Diagram"), "rectangle.connected.to.line.below", shortcut: shortcut(.openDiagram), actions?.openDiagram),
            tool("quick_info", L("Quick Info"), "info.circle", actions?.quickInfo),
            tool("show_ddl", L("Show DDL"), "chevron.left.forwardslash.chevron.right", actions?.showDDL),
            tool("refresh_schema", L("Refresh Schema"), "arrow.clockwise", if: hasSession, shortcut: shortcut(.refreshSchema), actions?.refreshSchema),
            tool("command_palette", L("Command Palette"), "command", shortcut: shortcut(.commandPalette), actions?.commandPalette),
            tool("disconnect", L("Disconnect"), "bolt.slash", actions?.disconnect),
            tool("ai_assistant", L("AI Assistant"), "sparkles", if: hasAny, shortcut: shortcut(.aiAssistant), actions?.toggleAI),
            tool("insights", L("Insights"), WorkspaceToolKind.insights.systemImage, if: hasIntelligence, actions?.showInsights),
            tool("graph_explorer", L("Graph Explorer"), WorkspaceToolKind.graphExplorer.systemImage, if: hasIntelligence, actions?.showGraphExplorer),
            tool("timeline", L("Schema History"), WorkspaceToolKind.timeline.systemImage, if: hasIntelligence, actions?.showTimeline),
        ] + ungrouped(actions) + intelligenceScreens(actions) + [
            tool("license", LicenseWording.sheetButtonLabel(), LicenseWording.sheetSystemImage(), actions?.unlockIntelligence),
        ]
    }

    /// Those of `general` that a part of the menu bar lists.
    static func general(_ ids: [String], _ actions: WorkspaceMenuActions?) -> [WorkspaceTool] {
        let tools = general(actions)
        return ids.compactMap { id in tools.first { $0.id == id } }
    }

    private static func shortcut(_ action: ShortcutAction) -> KeyboardShortcut { ShortcutStore.shared.keyboardShortcut(for: action) }

    /// A menu for one command would only hide it, so a group has at least two.
    static func groups(_ actions: WorkspaceMenuActions?) -> [(group: WorkspaceToolGroup, sections: [[WorkspaceTool]])] {
        WorkspaceToolGroup.allCases.map { ($0, sections(of: $0, actions)) }.filter { $0.1.joined().count > 1 }
    }

    /// The commands of the Database menu that stand by themselves below the
    /// groups: one alone in its group, and screens that name none.
    static func ungrouped(_ actions: WorkspaceMenuActions?) -> [WorkspaceTool] {
        WorkspaceToolGroup.allCases.map { sections(of: $0, actions).flatMap { $0 } }.filter { $0.count == 1 }.flatMap { $0 }
            + WorkspaceScreens.listed(in: .database).filter { $0.group == nil }.map { tool($0, actions) }
    }

    static func intelligenceScreens(_ actions: WorkspaceMenuActions?) -> [WorkspaceTool] {
        WorkspaceScreens.listed(in: .intelligence).map { tool($0, actions) }
    }

    private static func tool(_ screen: WorkspaceScreen, _ actions: WorkspaceMenuActions?) -> WorkspaceTool {
        tool(screen.action, screen.menuTitle, screen.systemImage, if: actions?.offers(screen), actions.map { actions in { actions.openScreen(screen.id) } })
    }

    private static func tool(
        _ id: String, _ title: String, _ systemImage: String, if isEnabled: Bool? = true, writes: Bool = false,
        shortcut: KeyboardShortcut? = nil, _ perform: (() -> Void)?
    ) -> WorkspaceTool {
        WorkspaceTool(
            id: id, title: title, systemImage: systemImage, isEnabled: isEnabled == true && perform != nil,
            startsWrite: writes, shortcut: shortcut, perform: perform ?? {}
        )
    }
}

/// The commands as items of a menu.
struct WorkspaceToolItems: View {
    let sections: [[WorkspaceTool]]
    /// Off in the toolbar, since the menu bar has the same shortcut.
    var hasShortcuts = false

    var body: some View {
        ForEach(Array(sections.enumerated()), id: \.offset) { place, tools in
            if place > 0 { Divider() }
            ForEach(tools) { tool in
                Button(tool.title, action: tool.perform)
                    .keyboardShortcut(hasShortcuts ? tool.shortcut : nil)
                    .disabled(!tool.isEnabled)
            }
        }
    }
}
