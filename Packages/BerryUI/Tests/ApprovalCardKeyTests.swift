import AppKit
import BerryDriverKit
import BerryDriverTestKit
import BerryLicense
import BerryStore
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Return is the key of a line break in the editor and of Send in the chat
/// field. A card that waits in the same window must not take it from them.
@MainActor
@Suite("Return key and the approval card", .serialized)
struct ApprovalCardKeyTests {
    @MainActor private struct Panel {
        let controller: AIPanelController
        let window: NSWindow

        func press(_ characters: String, code: UInt16) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code
            ))
            // As NSApplication does it: a view that takes the key as an
            // equivalent comes before the one with the keyboard.
            if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
        }

        func settle() async throws {
            for _ in 0..<10 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private func open() throws -> Panel {
        let url = try #require(URL(string: "https://example.invalid"))
        let controller = AIPanelController(
            license: LicenseManager(client: LicenseClient(baseURL: url)), backendURL: url, store: try BerryStore(path: ":memory:")
        )
        controller.useOfflineAccount()
        controller.licenseStatus = { .active(plan: "pro", daysLeft: 30) }
        controller.loadSettings = { _ in nil }
        controller.saveSettings = { _, _ in }
        let connection = PagedConnection(columns: ["a"], rows: [], hold: { _ in })
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "keys"),
            connection: connection, capabilities: Capabilities(), dialect: SQLiteDialect(),
            driverDisplayName: "Keys", tunnel: nil, recordHistory: false
        )
        controller.bind(session: session, catalog: nil, objects: [], profileID: nil)
        controller.giveConsentAndEnable()
        try #require(controller.availability == .ready)
        let content = HStack(spacing: 0) {
            SQLEditorTextView(text: .constant("SELECT 1"), onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {})
            AIPanelView(controller: controller, onUpgrade: {}).frame(width: 340)
        }
        return Panel(controller: controller, window: WorkspacePanes.openWindow(content, size: CGSize(width: 900, height: 560)))
    }

    /// Shows a card, gives the keyboard away and presses Return.
    private func pressReturn(focus: (Panel) throws -> Void, ask: @escaping (AIPanelController) async -> Void) async throws -> Bool {
        let panel = try open()
        defer { panel.window.close() }
        let asking = Task { await ask(panel.controller) }
        @MainActor func isAsking() -> Bool {
            if panel.controller.pendingApproval != nil { return true }
            return panel.controller.pendingMCPApproval != nil
        }
        for _ in 0..<2_000 where !isAsking() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(isAsking())
        try await panel.settle()
        try focus(panel)
        try await panel.settle()
        try panel.press("\r", code: 36)
        try await panel.settle()
        let stillAsks = isAsking()
        panel.controller.resolveApproval(false)
        panel.controller.resolveMCPApproval(false)
        await asking.value
        return stillAsks
    }

    private static let write: @MainActor (AIPanelController) async -> Void = {
        _ = await $0.requestApproval(sql: "DELETE FROM orders", danger: .confirm(.deleteWithoutWhere))
    }
    private static let tool: @MainActor (AIPanelController) async -> Void = {
        _ = await $0.requestMCPApproval(serverID: "files", toolName: "write", argumentsJSON: "{}")
    }

    @Test(arguments: [true, false])
    func returnElsewhereInTheWindowApprovesNothing(isWrite: Bool) async throws {
        let ask = isWrite ? Self.write : Self.tool
        let inEditor = try await pressReturn(focus: { $0.window.makeFirstResponder(try Self.editor(in: $0)) }, ask: ask)
        #expect(inEditor)
        let nowhere = try await pressReturn(focus: { $0.window.makeFirstResponder(nil) }, ask: ask)
        #expect(nowhere)
        let inChat = try await pressReturn(focus: { panel in
            panel.controller.draft = ""
            _ = try ViewSnapshot.editor(in: try #require(panel.window.contentView))
        }, ask: ask)
        #expect(inChat)
    }

    @Test(arguments: [true, false])
    func returnApprovesWhileTheCardHasTheKeyboard(isWrite: Bool) async throws {
        let stillAsks = try await pressReturn(focus: { panel in
            let editor = try Self.editor(in: panel)
            panel.window.makeFirstResponder(editor)
            // From the editor on, Tab reaches the card before the chat field.
            panel.window.selectKeyView(following: editor)
        }, ask: isWrite ? Self.write : Self.tool)
        #expect(!stillAsks)
    }

    private static func editor(in panel: Panel) throws -> NSTextView {
        try #require(PaneKeyboard.editor(in: panel.window)).textView
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil)) func pictures() async throws {
        let panel = try open()
        defer { panel.window.close() }
        let asking = Task { await Self.write(panel.controller) }
        for _ in 0..<2_000 where panel.controller.pendingApproval == nil { try await Task.sleep(for: .milliseconds(5)) }
        try await ViewSnapshot.write(
            "approval-card", size: CGSize(width: 340, height: 420), prepare: { root in
                root.window?.selectNextKeyView(nil)
            }, AIPanelView(controller: panel.controller, onUpgrade: {})
        )
        panel.controller.resolveApproval(false)
        await asking.value
    }
}
