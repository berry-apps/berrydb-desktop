import Testing

@testable import BerryUI

@MainActor
@Suite("Command Palette")
struct CommandPaletteEntryTests {
    private func entries() -> [CommandPaletteEntry] {
        [
            CommandPaletteEntry(title: "New SQL Tab", subtitle: "Open a new query editor", perform: {}),
            CommandPaletteEntry(title: "Refresh Schema", subtitle: "Re-read tables, views, and indexes", perform: {}),
            CommandPaletteEntry(title: "Backup…", subtitle: "Export a backup of this connection", perform: {}),
        ]
    }

    @Test func emptyQueryMatchesEverything() {
        #expect(CommandPaletteEntries.matching("", in: entries()).count == 3)
    }

    @Test func matchesCaseInsensitiveSubstringInTitle() {
        let matches = CommandPaletteEntries.matching("refresh", in: entries())
        #expect(matches.map(\.title) == ["Refresh Schema"])
    }

    @Test func matchesCaseInsensitiveSubstringInSubtitleToo() {
        // "tables" only appears in Refresh Schema's subtitle, not its title.
        let matches = CommandPaletteEntries.matching("tables", in: entries())
        #expect(matches.map(\.title) == ["Refresh Schema"])
    }

    @Test func noMatchReturnsEmpty() {
        #expect(CommandPaletteEntries.matching("xyz-nonexistent", in: entries()).isEmpty)
    }

    @Test func buildGatesEntriesByTheirCorrespondingFlag() {
        var didRun: [String] = []
        let actions = WorkspaceMenuActions(
            hasSession: false,
            canOpenQueryTab: true,
            hasAnySession: false,
            hasIntelligence: false,
            canImport: false,
            processListSupported: false,
            userManagementSupported: false,
            focusedTabIsEditor: false,
            focusedTabIsQueryable: false,
            saveCommand: .saveSQL(isEnabled: false),
            newConnection: { didRun.append("newConnection") },
            openSampleDatabase: {},
            openFile: {},
            newSQLTab: { didRun.append("newSQLTab") },
            runCurrent: {},
            runAll: {},
            format: {},
            toggleComment: {},
            goToLine: { didRun.append("goToLine") },
            save: {},
            splitEditor: {},
            showHistory: {},
            showSavedQueries: {},
            showInsights: {},
            showGraphExplorer: {},
            showTimeline: {},
            unlockIntelligence: {},
            newTable: {},
            importCSV: {},
            showProcesses: {},
            showStatements: { didRun.append("showStatements") },
            showUsers: {},
            refreshSchema: {},
            showAbout: {},
            disconnect: {},
            toggleAI: {},
            backup: {},
            goToTable: {},
            openDatabaseList: { didRun.append("openDatabaseList") },
            openDiagram: { didRun.append("openDiagram") },
            commandPalette: {}
        )
        let built = CommandPaletteEntries.build(from: actions)

        // canOpenQueryTab is true -> "New SQL Tab" is enabled and runs its closure.
        let newSQLTab = built.first { $0.title == "New SQL Tab" }
        #expect(newSQLTab?.isEnabled == true)
        newSQLTab?.perform()
        #expect(didRun == ["newSQLTab"])

        // There is a table to open -> "Open Diagram" is enabled.
        let openDiagram = built.first { $0.title == "Open Diagram" }
        #expect(openDiagram?.isEnabled == true)
        openDiagram?.perform()
        #expect(didRun == ["newSQLTab", "openDiagram"])

        // No object and no result is at hand -> disabled, but there.
        for action in ["quick_info", "show_ddl", "visualize_result"] {
            #expect(built.first { $0.action == action }?.isEnabled == false)
        }

        // No editor is in front -> "Go to Line…" is disabled, but there.
        let goToLine = built.first { $0.action == "go_to_line" }
        #expect(goToLine?.isEnabled == false)
        goToLine?.perform()
        #expect(didRun == ["newSQLTab", "openDiagram", "goToLine"])

        // The engine has a record of its statements.
        let statements = built.first { $0.action == "costly_statements" }
        #expect(statements?.isEnabled == true)
        statements?.perform()
        #expect(didRun.last == "showStatements")

        // The server has more than one database.
        let databases = built.first { $0.action == "open_another_database" }
        #expect(databases?.isEnabled == true)
        databases?.perform()
        #expect(didRun.last == "openDatabaseList")

        // hasSession is false -> "New Table…" is disabled.
        #expect(built.first { $0.title == "New Table…" }?.isEnabled == false)

        // It starts at the open connection, so it is there once one is open.
        #expect(built.first { $0.action == "compare_schemas" }?.isEnabled == false)

        // hasIntelligence is false -> "Insights"/"Graph Explorer" are disabled.
        #expect(built.first { $0.title == "Insights" }?.isEnabled == false)
        #expect(built.first { $0.title == "Graph Explorer" }?.isEnabled == false)

        // A document or key-value connection has no SQL session, and closes all the same.
        #expect(built.first { $0.action == "disconnect" }?.isEnabled == true)

        // No gating flag -> "New Connection…" is always enabled.
        #expect(built.first { $0.title == "New Connection…" }?.isEnabled == true)
    }

    /// Every built-in entry needs a non-empty, unique `action` id — it's the
 /// only thing `perform_ui_action` has to address an entry by,
    /// since `title` is localized and can't serve as a stable identifier.
    @Test func everyBuiltEntryHasAUniqueNonEmptyActionID() {
        let actions = WorkspaceMenuActions(
            hasSession: true, canOpenQueryTab: true, hasAnySession: true, hasIntelligence: true,
            canImport: true, processListSupported: true, userManagementSupported: true,
            focusedTabIsEditor: true, focusedTabIsQueryable: true, saveCommand: .saveSQL(isEnabled: true),
            newConnection: {}, openSampleDatabase: {}, openFile: {}, newSQLTab: {}, runCurrent: {}, runAll: {}, format: {},
            toggleComment: {}, save: {}, splitEditor: {}, showHistory: {},
            showSavedQueries: {}, showInsights: {}, showGraphExplorer: {}, showTimeline: {}, unlockIntelligence: {},
            newTable: {}, importCSV: {}, showProcesses: {}, showUsers: {}, refreshSchema: {}, showAbout: {},
            disconnect: nil, toggleAI: {}, backup: {}, goToTable: {}, commandPalette: {}
        )
        let entries = CommandPaletteEntries.build(from: actions)
        #expect(entries.first { $0.title == "Open Diagram" }?.isEnabled == false)
        #expect(entries.first { $0.action == "costly_statements" }?.isEnabled == false)
        #expect(entries.first { $0.action == "open_another_database" }?.isEnabled == false)
        #expect(entries.first { $0.action == "disconnect" }?.isEnabled == false)
        let ids = entries.map(\.action)
        #expect(ids.allSatisfy { !$0.isEmpty })
        #expect(Set(ids).count == ids.count)
    }
}
