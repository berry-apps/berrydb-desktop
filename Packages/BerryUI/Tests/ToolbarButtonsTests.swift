import AppKit
import BerryLicense
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Toolbar buttons")
struct ToolbarButtonsTests {
    private func shown(_ stored: String?) -> [String] { ToolbarButtons(stored: stored).shown.map(\.id) }

    // MARK: What is stored

    @Test func withoutAChoiceTheStandardIsShown() {
        // A group with one command so far has no button.
        let all = Set(ToolbarButtons(stored: nil).all.map(\.id))
        #expect(shown(nil) == ToolbarButtons.standard.filter(all.contains))
        #expect(ToolbarButtons(stored: nil).stored == nil)
    }

    @Test func noButtonAtAllIsAChoice() {
        #expect(shown("").isEmpty)
        #expect(ToolbarButtons(stored: "").stored == "")
    }

    /// A later version may have more buttons, and Plus has screens of its own.
    @Test func anUnknownButtonIsKeptButNotShown() {
        var buttons = ToolbarButtons(stored: "history,of_a_later_version,backup")
        #expect(buttons.shown.map(\.id) == ["history", "backup"])
        buttons.move("backup", by: -1)
        #expect(buttons.stored == "backup,history,of_a_later_version")
        buttons.remove("history")
        #expect(buttons.stored == "backup,of_a_later_version")
    }

    @Test func aButtonStandsThereOnce() {
        #expect(shown("history,history") == ["history"])
        var buttons = ToolbarButtons(stored: "history")
        buttons.add("history")
        #expect(buttons.stored == "history")
    }

    @Test func theStandardChosenAgainFollowsLaterVersions() {
        var buttons = ToolbarButtons(stored: nil)
        buttons.remove("license")
        #expect(buttons.stored?.isEmpty == false)
        buttons.add("license")
        #expect(buttons.stored == nil)
    }

    // MARK: Order

    @Test func aButtonMovesOnlyAmongThoseOfItsPart() {
        var buttons = ToolbarButtons(stored: "history,backup,group.server,ai_assistant")
        #expect(!buttons.canMove("history", by: -1) && buttons.canMove("history", by: 1))
        #expect(!buttons.canMove("backup", by: 1) && !buttons.canMove("group.server", by: 1))
        buttons.move("backup", by: 1)
        #expect(buttons.shown.map(\.id) == ["history", "backup", "group.server", "ai_assistant"])
        buttons.move("history", by: 1)
        #expect(buttons.shown.map(\.id) == ["backup", "history", "group.server", "ai_assistant"])
        // Dragged past the end of its part, it stops there.
        buttons.move(IndexSet(integer: 0), to: 4)
        #expect(buttons.shown.map(\.id) == ["history", "backup", "group.server", "ai_assistant"])
    }

    @Test func theFirstNineCommandsHaveKeys() {
        let ids = ToolbarButtons(stored: nil).all.compactMap { if case .tool(let tool) = $0 { tool.id } else { nil } }
        let buttons = ToolbarButtons(stored: (["group.server"] + ids).joined(separator: ","))
        #expect(buttons.numbered.count == 9)
        #expect(buttons.keys(of: "group.server") == nil)
        #expect(buttons.keys(of: buttons.numbered[0].id) == "⌥⌘1")
    }

    // MARK: The commands

    @Test func everyCommandHasAnIDOfItsOwn() {
        let ids = ToolbarButtons(stored: nil).all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(ids.allSatisfy { !$0.contains(",") })
        let unknown = Set(ToolbarButtons.standard).subtracting(ids)
        #expect(unknown.allSatisfy { $0.hasPrefix("group.") }, "\(unknown)")
    }

    @Test func withoutAWorkspaceEveryCommandIsThereAndInactive() {
        for group in WorkspaceToolGroup.allCases {
            let tools = WorkspaceTools.sections(of: group, nil).flatMap { $0 }
            #expect(!tools.isEmpty, "\(group)")
            #expect(tools.allSatisfy { !$0.isEnabled })
        }
        #expect(WorkspaceTools.general(nil).allSatisfy { !$0.isEnabled })
    }

    @Test func aGroupHasAtLeastTwoCommands() {
        #expect(WorkspaceTools.groups(nil).allSatisfy { $0.sections.joined().count > 1 })
        let offered = Set(ToolbarButtons(stored: nil).all.map(\.id))
        for group in WorkspaceToolGroup.allCases {
            for tool in WorkspaceTools.sections(of: group, nil).joined() { #expect(offered.contains(tool.id), "\(tool.id)") }
        }
    }

    @Test func commandsFollowTheConnection() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let (workspace, window) = try WorkspacePanes.open(vm)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        var actions = workspace.menuActions, ran: [String] = []
        func tool(_ id: String) throws -> WorkspaceTool { try #require(ToolbarButtons(stored: id, actions).tools.first) }
        #expect(try !tool("new_table").isEnabled && !tool("ai_assistant").isEnabled && !tool("insights").isEnabled)

        actions.hasAnySession = true
        actions.newCollection = { ran.append("collection") }
        #expect(try tool("new_table").title == L("New Collection…"))
        try tool("new_table").perform()
        #expect(ran == ["collection"])
        #expect(try tool("ai_assistant").isEnabled && tool("artifacts").isEnabled && tool("backup").isEnabled)
        #expect(try !tool("insights").isEnabled && !tool("import_sql").isEnabled && !tool("processes").isEnabled)

        actions.canWrite = false
        #expect(try !tool("new_table").isEnabled && !tool("restore").isEnabled)

        // The palette says the same.
        for entry in CommandPaletteEntries.build(from: actions) {
            guard let tool = ToolbarButtons(stored: entry.action, actions).tools.first else { continue }
            #expect(entry.isEnabled == tool.isEnabled && entry.title == tool.title, "\(entry.action)")
        }
    }

    @Test func everySymbolExists() {
        for button in ToolbarButtons(stored: nil).all {
            #expect(NSImage(systemSymbolName: button.systemImage, accessibilityDescription: nil) != nil, "\(button.systemImage)")
        }
    }
}
