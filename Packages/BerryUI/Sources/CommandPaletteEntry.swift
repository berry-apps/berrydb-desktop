import Foundation

/// One action offered in the Command Palette
/// ⌘K).
public struct CommandPaletteEntry: Identifiable {
    /// Two entries can have one title. Those without an action are told apart
    /// by it all the same.
    public var id: String { action.isEmpty ? title : action }
    public let title: String
    public let subtitle: String
    public let isEnabled: Bool
    public let perform: () -> Void
 /// Stable, locale-independent identifier for AI routing ('s
    /// `perform_ui_action` tool) — `title` can't serve this role since it's
    /// localized. Defaulted so existing direct-construction call sites (tests)
    /// that predate AI routing keep compiling unchanged.
    public let action: String

    public init(
        title: String, subtitle: String, isEnabled: Bool = true, action: String = "",
        perform: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isEnabled = isEnabled
        self.action = action
        self.perform = perform
    }
}

public enum CommandPaletteEntries {
    /// Builds the palette from the same actions the menu bar uses
    /// (`WorkspaceMenuActions`) — one registry, two front doors (⌘K and the
    /// menu bar), so nothing added to the menu goes missing from the palette.
    /// v1 is a fixed, curated subset (the ones worth reaching without the
    /// mouse) rather than every menu item — natural-language routing to a
 /// wider action set is a documented v2.
    @MainActor
    public static func build(from actions: WorkspaceMenuActions) -> [CommandPaletteEntry] {
        let tools = Dictionary(
            (WorkspaceTools.general(actions) + WorkspaceToolGroup.allCases.flatMap { WorkspaceTools.sections(of: $0, actions).joined() }).map { ($0.id, $0) }
        ) { first, _ in first }
        // Named and enabled as in the menus.
        func entry(_ id: String, _ subtitle: String) -> CommandPaletteEntry {
            guard let tool = tools[id] else { preconditionFailure("no command \(id)") }
            return CommandPaletteEntry(title: tool.title, subtitle: subtitle, isEnabled: tool.isEnabled, action: id, perform: tool.perform)
        }
        let first: [CommandPaletteEntry] = [
            entry("new_sql_tab", L("Open a new query editor")),
            CommandPaletteEntry(
                title: L("New DynamoDB Query"), subtitle: L("Query, scan or write items without PartiQL"),
                isEnabled: actions.newItemQuery != nil, action: "new_dynamodb_query", perform: actions.newItemQuery ?? {}
            ),
            entry("go_to_table", L("Jump to a table or collection")),
            entry("open_another_database", L("The databases of the server, each in a window of its own")),
            entry("open_diagram", L("Of the open or selected table, or of the whole schema")),
            entry("quick_info", L("The main facts about the open or selected object")),
            entry("show_ddl", L("The definition of the open or selected object")),
            CommandPaletteEntry(
                title: L("Visualize Result"), subtitle: L("A chart of the result in front"),
                isEnabled: actions.visualizeResult != nil, action: "visualize_result", perform: actions.visualizeResult ?? {}
            ),
            CommandPaletteEntry(
                title: L("Show Tables as Diagram"), subtitle: L("Of the statement at the caret"),
                isEnabled: actions.showTablesAsDiagram != nil, action: "show_tables_as_diagram", perform: actions.showTablesAsDiagram ?? {}
            ),
            CommandPaletteEntry(
                title: L("Go to Line…"), subtitle: L("Move to a line in the SQL editor"),
                isEnabled: actions.focusedTabIsEditor, action: "go_to_line", perform: actions.goToLine
            ),
            entry("new_table", L("Create a table")),
            entry("refresh_schema", L("Re-read tables, views, and indexes")),
            entry("history", L("Recently run queries")),
            entry("saved_queries", L("Open a saved query")),
            entry("artifacts", L("What the assistant saved")),
            entry("costly_statements", L("What the server's statements cost")),
            entry("insights", L("Findings about the schema, its statistics and recent queries")),
            entry("graph_explorer", L("Table dependencies and blast radius")),
            entry("timeline", L("Schema change history")),
            entry("compare_schemas", L("What differs between two databases")),
        ]
        let screens = WorkspaceScreens.all.map { screen in
            CommandPaletteEntry(
                title: screen.menuTitle, subtitle: screen.subtitle,
                isEnabled: actions.offers(screen), action: screen.action, perform: { actions.openScreen(screen.id) }
            )
        }
        let last: [CommandPaletteEntry] = [
            entry("import_csv", L("Load a CSV file into a table")),
            entry("backup", L("Export a backup of this connection")),
            entry("ai_assistant", L("Ask about this schema")),
            CommandPaletteEntry(
                title: L("Ask About This Screen…"), subtitle: L("Of a plan, the insights, the graph, the schema history or the server activity"),
                isEnabled: actions.askAboutScreen != nil, action: "ask_about_screen", perform: actions.askAboutScreen ?? {}
            ),
            CommandPaletteEntry(
                title: L("New Connection…"), subtitle: L("Connect to a database"),
                isEnabled: true, action: "new_connection", perform: actions.newConnection
            ),
            entry("disconnect", L("Close the current connection")),
        ]
        return first + screens + last
    }

    /// Case-insensitive substring match on title or subtitle. Empty query
    /// matches everything — same convention as `ChatCommands.matching`.
    public static func matching(_ query: String, in entries: [CommandPaletteEntry]) -> [CommandPaletteEntry] {
        guard !query.isEmpty else { return entries }
        let needle = query.lowercased()
        return entries.filter {
            $0.title.lowercased().contains(needle) || $0.subtitle.lowercased().contains(needle)
        }
    }
}
