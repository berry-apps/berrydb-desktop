import AppKit
import SwiftUI

/// What the save shortcut (⌘S unless remapped) does in the active tab. One
/// menu item carries it, because two with the same key equivalent would leave
/// it to AppKit which of them answers.
public enum SaveCommand: Equatable {
    /// Saves the text of a query tab.
    case saveSQL(isEnabled: Bool)
    /// Shows the SQL of the edits staged in a table tab.
    case reviewChanges(isEnabled: Bool)
    /// Saves the definition that is shown in the tab of an object.
    case saveDefinition(isEnabled: Bool)
    /// Saves the picture of a chart.
    case saveChart(isEnabled: Bool)

    @MainActor
    init(activeTab: WorkspaceTab?, hasSession: Bool) {
        self = switch activeTab {
        case .table(let state): .reviewChanges(isEnabled: hasSession && state.canReview)
        // The key reaches this item when the Commit button of an open review
        // does not take it, for example while a name still has to be typed.
        case .editor(let document): .saveSQL(isEnabled: !document.results.contains { $0.editing.staging.review != nil })
        case .mongoShell: .saveSQL(isEnabled: true)
        case .object(let state): .saveDefinition(isEnabled: state.section == .definition && state.canCopy)
        case .chart(let state): .saveChart(isEnabled: state.model.canCopy)
        default: .saveSQL(isEnabled: false)
        }
    }

    var title: String {
        switch self {
        case .saveSQL: L("Save SQL")
        case .reviewChanges: L("Review Changes…")
        case .saveDefinition: L("Save as .sql…")
        case .saveChart: L("Save as PNG…")
        }
    }

    var isEnabled: Bool {
        switch self {
        case .saveSQL(let isEnabled), .reviewChanges(let isEnabled), .saveDefinition(let isEnabled),
             .saveChart(let isEnabled): isEnabled
        }
    }
}

/// What the Database menu does with names and descriptions.
public struct AnnotationCommands {
    public var export: () -> Void
    public var importFile: () -> Void
    public var showUnattached: () -> Void

    public init(export: @escaping () -> Void, importFile: @escaping () -> Void, showUnattached: @escaping () -> Void) {
        self.export = export
        self.importFile = importFile
        self.showUnattached = showUnattached
    }
}

/// Actions the workspace publishes to the macOS menu bar. The window fills this
/// in and exposes it via `.focusedSceneValue`; `WorkspaceCommands` reads it so
/// every feature has a real menu-bar home with a keyboard shortcut, instead of
/// hiding behind toolbar chevrons.
public struct WorkspaceMenuActions {
    // State that gates menu items.
    public var hasSession: Bool
    /// True when a query tab can be opened right now: any SQL or data-source
    /// session. Gates "New SQL Tab" so document, vector and search
    /// connections reach `newQueryTab()` via menu/⌘T, not just by
    /// double-clicking a collection in the sidebar.
    public var canOpenQueryTab: Bool
    /// True for SQL, Mongo, OR Qdrant sessions — gates History/Saved Queries,
    /// which are meaningful regardless of which kind of session is active
    /// (history recording and the saved-queries panel both work for all three).
    public var hasAnySession: Bool
    public var hasIntelligence: Bool
    public var canImport: Bool
    /// False while the connection is in read-only mode.
    public var canWrite: Bool
    public var processListSupported: Bool
 /// User & permission management.
    public var userManagementSupported: Bool
    public var focusedTabIsEditor: Bool
    /// True for `.editor` OR `.mongoShell` tabs — gates Run, which works on
    /// both. `focusedTabIsEditor` above stays editor-only and
    /// keeps gating Format/Toggle Comment, which Mongo shell doesn't have.
    public var focusedTabIsQueryable: Bool
    public var saveCommand: SaveCommand

    // Commands.
    public var newConnection: () -> Void
    /// Builds the sample database if needed and connects to it.
    public var openSampleDatabase: () -> Void
    public var openFile: () -> Void
    public var newSQLTab: () -> Void
    /// Nil on a connection without the item API of DynamoDB.
    public var newItemQuery: (() -> Void)?
    public var runCurrent: () -> Void
    public var runAll: () -> Void
    public var format: () -> Void
    public var toggleComment: () -> Void
    public var goToLine: () -> Void
    /// Carries out `saveCommand`.
    public var save: () -> Void
    public var splitEditor: () -> Void
    public var showHistory: () -> Void
    public var showSavedQueries: () -> Void
    public var showInsights: () -> Void
    public var showGraphExplorer: () -> Void
 /// Time Machine Timeline.
    public var showTimeline: () -> Void
    public var compareSchemas: () -> Void
    /// The ids of those of `WorkspaceScreens` that can be opened now.
    public var enabledScreens: Set<String>
    public var openScreen: (String) -> Void
    public var unlockIntelligence: () -> Void
    public var newTable: () -> Void
    public var importCSV: () -> Void
    public var importSQL: () -> Void
    public var showProcesses: () -> Void
    /// Nil for a server that keeps no record of its statements.
    public var showStatements: (() -> Void)?
    public var showUsers: () -> Void
    public var refreshSchema: () -> Void
    public var showAbout: () -> Void
    /// Nil without a connection of any kind.
    public var disconnect: (() -> Void)?
    public var toggleAI: () -> Void
    /// Backup manager (feature/04) — enabled for any session (SQL dump, or a
    /// Mongo/Qdrant bundle).
    public var backup: () -> Void
    /// Restore database from dump or backup file
    public var restoreDump: () -> Void
 /// Global quick-open: fuzzy-search tables/views/collections from
    /// anywhere, not just via the sidebar's own filter field.
    public var goToTable: () -> Void
    /// Opens the list of the server's databases. Nil where it has one, or none
    /// is open.
    public var openDatabaseList: (() -> Void)?
    /// Opens the diagram of the table at hand, or of the only schema. Nil
    /// when there is neither.
    public var openDiagram: (() -> Void)?
    /// Opens the tab of the object at hand at its definition. Nil without one.
    public var showDDL: (() -> Void)?
    /// Opens that tab at its overview, which only tables and views have.
    public var quickInfo: (() -> Void)?
    /// Draws the result that is in front. Nil when it has no rows to draw.
    public var visualizeResult: (() -> Void)?
    /// Opens a diagram of the tables in the statement at the caret. Nil when
    /// no editor with a connection that has diagrams is in front.
    public var showTablesAsDiagram: (() -> Void)?
    /// Opens Ask on the screen in front. Nil when that has no Ask button.
    public var askAboutScreen: (() -> Void)?
    /// Nil when no diagram is in front.
    public var printDiagram: (() -> Void)?
 /// Global command palette (⌘K): fuzzy-search and run a workspace
    /// action from anywhere.
    public var commandPalette: () -> Void
    /// Opens the import of an earlier version's data folder; nil where
    /// there is nothing to import from, outside the sandbox.
    public var importLegacyData: (() -> Void)?
    /// Nil without a saved connection to a database with tables. They change
    /// nothing in the database, so a read-only connection has them too.
    public var annotations: AnnotationCommands?

    /// Whether the menu and the palette offer `screen` now.
    func offers(_ screen: WorkspaceScreen) -> Bool {
        enabledScreens.contains(screen.id) && (screen.menu != .intelligence || hasIntelligence)
    }

    public init(
        hasSession: Bool,
        canOpenQueryTab: Bool,
        hasAnySession: Bool,
        hasIntelligence: Bool,
        canImport: Bool,
        canWrite: Bool = true,
        processListSupported: Bool,
        userManagementSupported: Bool,
        focusedTabIsEditor: Bool,
        focusedTabIsQueryable: Bool,
        saveCommand: SaveCommand,
        newConnection: @escaping () -> Void,
        openSampleDatabase: @escaping () -> Void,
        openFile: @escaping () -> Void,
        newSQLTab: @escaping () -> Void,
        newItemQuery: (() -> Void)? = nil,
        runCurrent: @escaping () -> Void,
        runAll: @escaping () -> Void,
        format: @escaping () -> Void,
        toggleComment: @escaping () -> Void,
        goToLine: @escaping () -> Void = {},
        save: @escaping () -> Void,
        splitEditor: @escaping () -> Void,
        showHistory: @escaping () -> Void,
        showSavedQueries: @escaping () -> Void,
        showInsights: @escaping () -> Void,
        showGraphExplorer: @escaping () -> Void,
        showTimeline: @escaping () -> Void,
        compareSchemas: @escaping () -> Void = {},
        enabledScreens: Set<String> = [],
        openScreen: @escaping (String) -> Void = { _ in },
        unlockIntelligence: @escaping () -> Void,
        newTable: @escaping () -> Void,
        importCSV: @escaping () -> Void,
        importSQL: @escaping () -> Void = {},
        showProcesses: @escaping () -> Void,
        showStatements: (() -> Void)? = nil,
        showUsers: @escaping () -> Void,
        refreshSchema: @escaping () -> Void,
        showAbout: @escaping () -> Void,
        disconnect: (() -> Void)?,
        toggleAI: @escaping () -> Void,
        backup: @escaping () -> Void,
        restoreDump: @escaping () -> Void = {},
        goToTable: @escaping () -> Void,
        openDatabaseList: (() -> Void)? = nil,
        openDiagram: (() -> Void)? = nil,
        showDDL: (() -> Void)? = nil,
        quickInfo: (() -> Void)? = nil,
        visualizeResult: (() -> Void)? = nil,
        showTablesAsDiagram: (() -> Void)? = nil,
        askAboutScreen: (() -> Void)? = nil,
        printDiagram: (() -> Void)? = nil,
        commandPalette: @escaping () -> Void,
        importLegacyData: (() -> Void)? = nil,
        annotations: AnnotationCommands? = nil
    ) {
        self.hasSession = hasSession
        self.canOpenQueryTab = canOpenQueryTab
        self.hasAnySession = hasAnySession
        self.hasIntelligence = hasIntelligence
        self.canImport = canImport
        self.canWrite = canWrite
        self.processListSupported = processListSupported
        self.userManagementSupported = userManagementSupported
        self.focusedTabIsEditor = focusedTabIsEditor
        self.focusedTabIsQueryable = focusedTabIsQueryable
        self.saveCommand = saveCommand
        self.newConnection = newConnection
        self.openSampleDatabase = openSampleDatabase
        self.openFile = openFile
        self.newSQLTab = newSQLTab
        self.newItemQuery = newItemQuery
        self.runCurrent = runCurrent
        self.runAll = runAll
        self.format = format
        self.toggleComment = toggleComment
        self.goToLine = goToLine
        self.save = save
        self.splitEditor = splitEditor
        self.showHistory = showHistory
        self.showSavedQueries = showSavedQueries
        self.showInsights = showInsights
        self.showGraphExplorer = showGraphExplorer
        self.showTimeline = showTimeline
        self.compareSchemas = compareSchemas
        self.enabledScreens = enabledScreens
        self.openScreen = openScreen
        self.unlockIntelligence = unlockIntelligence
        self.newTable = newTable
        self.importCSV = importCSV
        self.importSQL = importSQL
        self.showProcesses = showProcesses
        self.showStatements = showStatements
        self.showUsers = showUsers
        self.refreshSchema = refreshSchema
        self.showAbout = showAbout
        self.disconnect = disconnect
        self.toggleAI = toggleAI
        self.backup = backup
        self.restoreDump = restoreDump
        self.goToTable = goToTable
        self.openDatabaseList = openDatabaseList
        self.openDiagram = openDiagram
        self.showDDL = showDDL
        self.quickInfo = quickInfo
        self.visualizeResult = visualizeResult
        self.showTablesAsDiagram = showTablesAsDiagram
        self.askAboutScreen = askAboutScreen
        self.printDiagram = printDiagram
        self.commandPalette = commandPalette
        self.importLegacyData = importLegacyData
        self.annotations = annotations
    }
}

private struct WorkspaceMenuActionsKey: FocusedValueKey {
    typealias Value = WorkspaceMenuActions
}

public extension FocusedValues {
    var workspaceMenu: WorkspaceMenuActions? {
        get { self[WorkspaceMenuActionsKey.self] }
        set { self[WorkspaceMenuActionsKey.self] = newValue }
    }
}

/// The BerryDB menu bar. Add to the scene with `.commands { WorkspaceCommands() }`.
public struct WorkspaceCommands: Commands {
    @FocusedValue(\.workspaceMenu) private var actions
    @Environment(\.openWindow) private var openWindow
    /// Bumped by ShortcutStore on every remap so the menu rebuilds with the
 /// user's combos (shortcut editor).
    @AppStorage("berry.shortcutsRev") private var shortcutsRev = 0
    // Not from `actions`, which there are none of while Settings is in front.
    @AppStorage(AppPreference.warnsBeforeDeletingData) private var warnsBeforeDeletingData = true
    /// `nil` in the App Store build, which has no in-app updater.
    private let checkForUpdates: (() -> Void)?

    public init(checkForUpdates: (() -> Void)? = nil) {
        self.checkForUpdates = checkForUpdates
    }

    /// The workspace window publishes `actions` only while it is focused.
    /// With another window in front, such as Settings, the menu item falls
    /// back to the standard About panel, which reads the name, icon and
    /// version from the bundle's Info.plist.
    @MainActor
    private func showAbout() {
        if let actions {
            actions.showAbout()
        } else {
            NSApp.orderFrontStandardAboutPanel(nil)
        }
    }

    private func combo(_ action: ShortcutAction) -> KeyboardShortcut {
        _ = shortcutsRev // menu re-evaluates when a shortcut changes
        return ShortcutStore.shared.keyboardShortcut(for: action)
    }

    /// Never disabled: without an editor to go to, the command beeps.
    private func editorCommands(_ commands: [EditorCommand]) -> some View {
        _ = shortcutsRev
        return ForEach(commands) { command in
            Button(command.title) { command.send() }
                .keyboardShortcut(command.keyboardShortcut)
        }
    }

    @MainActor
    private func screenItems(in menu: WorkspaceScreen.Menu) -> some View {
        ForEach(WorkspaceScreens.listed(in: menu)) { screen in
            Button(screen.menuTitle) { actions?.openScreen(screen.id) }
                .disabled(actions?.offers(screen) != true)
        }
    }

    public var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(L("About BerryDB")) { showAbout() }
            if let checkForUpdates {
                Button(L("Check for Updates…")) { checkForUpdates() }
            }
        }

        CommandGroup(replacing: .help) {
            Button(L("BerryDB Documentation")) { NSWorkspace.shared.open(BerryLinks.documentation) }
            Button(L("Privacy Policy")) { NSWorkspace.shared.open(BerryLinks.privacyPolicy) }
            // Not one of `actions`, so it works without a workspace window.
            Button(L("Acknowledgements")) { openWindow(id: AcknowledgementsView.windowID) }
        }
        // File → connection / tab / open, next to the system "New" group.
        CommandGroup(after: .newItem) {
            Button(L("New Connection…")) { actions?.newConnection() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button(L("Open Sample Database")) { actions?.openSampleDatabase() }
            Button(L("New SQL Tab")) { actions?.newSQLTab() }
                .keyboardShortcut(combo(.newSQLTab))
                .disabled(actions?.canOpenQueryTab != true)
            if let newItemQuery = actions?.newItemQuery {
                Button(L("New DynamoDB Query")) { newItemQuery() }
            }
            Button(L("Open Database or SQL File…")) { actions?.openFile() }
                .keyboardShortcut("o", modifiers: .command)
            // In the File menu rather than Settings: it acts on the app's
            // data files, like opening one, and Settings holds preferences.
            if let importLegacyData = actions?.importLegacyData {
                Button(L("Import Data from an Earlier Version…")) { importLegacyData() }
            }
            Divider()
        }

        // Without ⌘P, which goes to a table.
        CommandGroup(replacing: .printItem) {
            Button(L("Print…")) { actions?.printDiagram?() }
                .disabled(actions?.printDiagram == nil)
        }

        CommandGroup(after: .textEditing) {
            Menu(L("Find")) { editorCommands([.find, .replace, .next, .previous, .useSelection]) }
        }

        CommandMenu(L("Query")) {
 // One exec action: Run executes every statement in the
            // active editor.
            Button(L("Run")) { actions?.runAll() }
                .keyboardShortcut(combo(.run))
                .disabled(actions?.focusedTabIsQueryable != true)
            Button(L("Format")) { actions?.format() }
                .keyboardShortcut(combo(.format))
                .disabled(actions?.focusedTabIsEditor != true)
            Button(L("Toggle Comment")) { actions?.toggleComment() }
                .keyboardShortcut(combo(.toggleComment))
                .disabled(actions?.focusedTabIsEditor != true)
            Button(L("Show Tables as Diagram")) { actions?.showTablesAsDiagram?() }
                .disabled(actions?.showTablesAsDiagram == nil)
            Button(L("Visualize Result")) { actions?.visualizeResult?() }
                .disabled(actions?.visualizeResult == nil)
            Button(L("Go to Line…")) { actions?.goToLine() }
                .keyboardShortcut(combo(.goToLine))
                .disabled(actions?.focusedTabIsEditor != true)
            Button((actions?.saveCommand ?? .saveSQL(isEnabled: false)).title) { actions?.save() }
                .keyboardShortcut(combo(.saveSQL))
                .disabled(actions?.saveCommand.isEnabled != true)
            Divider()
            Toggle(L("Warn Before Deleting Data"), isOn: $warnsBeforeDeletingData)
            Divider()
            Button(L("Split Editor")) { actions?.splitEditor() }
                .keyboardShortcut(combo(.splitEditor))
                .disabled(actions?.hasSession != true)
            Divider()
            Button(L("History")) { actions?.showHistory() }
                .keyboardShortcut(combo(.history))
                .disabled(actions?.hasAnySession != true)
            Button(L("Saved Queries")) { actions?.showSavedQueries() }
                .keyboardShortcut(combo(.savedQueries))
                .disabled(actions?.hasAnySession != true)
            // Not one of `actions`: it needs no connection and no workspace.
            Button(L("Saved Plans")) { openWindow(id: SavedPlansView.windowID) }
        }

        CommandMenu(L("Database")) {
            Button(L("Go to Table…")) { actions?.goToTable() }
                .keyboardShortcut(combo(.goToTable))
                .disabled(actions?.hasAnySession != true)
            Button(L("Open Another Database…")) { actions?.openDatabaseList?() }
                .disabled(actions?.openDatabaseList == nil)
            Button(L("Open Diagram")) { actions?.openDiagram?() }
                .keyboardShortcut(combo(.openDiagram))
                .disabled(actions?.openDiagram == nil)
            Button(L("Quick Info")) { actions?.quickInfo?() }
                .disabled(actions?.quickInfo == nil)
            Button(L("Show DDL")) { actions?.showDDL?() }
                .disabled(actions?.showDDL == nil)
            Divider()
            Button(L("New Table…")) { actions?.newTable() }
                .disabled(actions?.hasSession != true || actions?.canWrite != true)
            Button(L("Import CSV…")) { actions?.importCSV() }
                .disabled(actions?.canImport != true)
            Button(L("Import SQL File…")) { actions?.importSQL() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(actions?.hasSession != true || actions?.canWrite != true)
            if actions?.processListSupported == true {
                Button(L("Processes")) { actions?.showProcesses() }
            }
            if let showStatements = actions?.showStatements {
                Button(L("Costly Statements"), action: showStatements)
            }
            if actions?.userManagementSupported == true {
                Button(L("Users")) { actions?.showUsers() }
            }
            Divider()
            Button(L("Backup…")) { actions?.backup() }
                .disabled(actions?.hasAnySession != true)
            Button(L("Restore Database from File…")) { actions?.restoreDump() }
                .disabled(actions?.hasAnySession != true || actions?.canWrite != true)
            Divider()
            Button(L("Compare Schemas…")) { actions?.compareSchemas() }
                .disabled(actions?.hasSession != true)
            screenItems(in: .database)
            Group {
                Button(L("Export Names and Descriptions…")) { actions?.annotations?.export() }
                Button(L("Import Names and Descriptions…")) { actions?.annotations?.importFile() }
                Button(L("Names without a Place…")) { actions?.annotations?.showUnattached() }
            }
            .disabled(actions?.annotations == nil)
            Divider()
            Button(L("Refresh Schema")) { actions?.refreshSchema() }
                .keyboardShortcut(combo(.refreshSchema))
                .disabled(actions?.hasSession != true)
            Button(L("Disconnect")) { actions?.disconnect?() }
                .disabled(actions?.disconnect == nil)
        }

        CommandMenu(L("Intelligence")) {
            if actions?.hasIntelligence == true {
                Button(L("Insights")) { actions?.showInsights() }
                Button(L("Graph Explorer")) { actions?.showGraphExplorer() }
                Button(L("Time Machine")) { actions?.showTimeline() }
                screenItems(in: .intelligence)
                Divider()
                Button(LicenseWording.sheetMenuItem()) { actions?.unlockIntelligence() }
            } else {
                Button(L("Unlock Intelligence…")) { actions?.unlockIntelligence() }
            }
        }

        // The standard View menu. macOS adds Show Tab Bar, Show All Tabs and
        // Enter Full Screen to it by itself.
        CommandGroup(after: .sidebar) {
            ButtonLabelsPicker()
            editorCommands([.larger, .smaller, .actualSize])
            Divider()
            Button(L("Command Palette")) { actions?.commandPalette() }
                .keyboardShortcut(combo(.commandPalette))
            Button(L("AI Assistant")) { actions?.toggleAI() }
                .keyboardShortcut(combo(.aiAssistant))
                .disabled(actions?.hasSession != true)
            Button(L("Ask About This Screen…")) { actions?.askAboutScreen?() }
                .keyboardShortcut(combo(.askAboutScreen))
                .disabled(actions?.askAboutScreen == nil)
        }
    }
}
