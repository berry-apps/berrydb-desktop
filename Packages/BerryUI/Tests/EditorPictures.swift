import AppKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The states of the Find bar and of the editor settings, for a person to
/// look at.
@MainActor
@Suite("Editor pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct EditorPictures {
    private static let script = """
    -- Đơn hàng của khách ở Đà Nẵng
    SELECT o.id, o.customer_id, SUM(i.price * 2) AS total
    FROM orders o
    \tJOIN customers c ON c.id = o.customer_id
    WHERE c.city = 'Đà Nẵng' AND o.id > 100
    GROUP BY o.id, o.customer_id;

    SELECT nmae, id FROM customers WHERE id = 7;
    """

    private func settings(_ style: EditorStyle = EditorStyle()) throws -> EditorSettings {
        let settings = EditorSettings(defaults: try #require(UserDefaults(suiteName: "EditorPictures-\(UUID().uuidString)")))
        settings.style = style
        return settings
    }

    private func editor(in view: NSView) throws -> NumberedEditorView {
        try #require(view.window.flatMap(PaneKeyboard.editor))
    }

    private func write(
        _ name: String, _ query: FindQuery? = nil, replacing: Bool = false, width: CGFloat = 720, style: EditorStyle = EditorStyle(), error: Bool = false,
        then act: @escaping (EditorFinder) -> Void = { _ in }
    ) async throws {
        var mark: ErrorMark?
        if error {
            let text = Self.script as NSString, statement = text.range(of: "SELECT nmae, id FROM customers WHERE id = 7")
            mark = ErrorMark(.init(sql: text.substring(with: statement), range: statement), place: text.range(of: "nmae"), among: [], in: Self.script, driver: .sqlite)
        }
        let view = SQLEditorTextView(
            text: .constant(Self.script), onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {}, errorMark: mark, settings: try settings(style)
        )
        try await ViewSnapshot.write(name, size: CGSize(width: width, height: 300), prepare: { root in
            guard let query else { return }
            let editor = try self.editor(in: root)
            editor.lastFind = LastFind()
            editor.textView.setSelectedRange((Self.script as NSString).range(of: "SELECT o.id, o.customer_id, SUM(i.price * 2) AS total\nFROM orders o\n"))
            editor.perform(replacing ? .replace : .find)
            let finder = try #require(editor.finder)
            finder.bar.set(query, replacement: replacing ? "mã" : "")
            finder.queryChanged()
            for _ in 0..<400 where finder.isSearching { try await Task.sleep(nanoseconds: 5_000_000) }
            act(finder)
            for _ in 0..<400 where finder.isSearching { try await Task.sleep(nanoseconds: 5_000_000) }
        }, view)
    }

    @Test func theFindBar() async throws {
        try await write("editor-closed", error: true)
        try await write("editor-matches", FindQuery(text: "id"), error: true)
        try await write("editor-no-match", FindQuery(text: "invoice", matchesCase: true))
        try await write("editor-invalid", FindQuery(text: "id(", isExpression: true))
        try await write("editor-replace", FindQuery(text: "id", wholeWords: true), replacing: true)
        try await write("editor-replaced", FindQuery(text: "id", wholeWords: true), replacing: true) { $0.replaceAll() }
        try await write("editor-selection", FindQuery(text: "o"), replacing: true) { $0.bar.inSelection.performClick(nil) }
        try await write("editor-narrow", FindQuery(text: "id"), replacing: true, width: 340)
        try await write("editor-large", FindQuery(text: "id"), style: EditorStyle(size: 26), error: true)
    }

    @Test func theStatementAtTheCaret() async throws {
        let statement = (Self.script as NSString).range(of: "SELECT nmae, id FROM customers WHERE id = 7;")
        let whole = NSRange(location: 0, length: statement.location - 2)
        for (name, range) in [("first", whole), ("last", statement)] {
            let view = SQLEditorTextView(
                text: .constant(Self.script), onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {},
                statementAtCaret: range, settings: try settings()
            )
            try await ViewSnapshot.write("editor-caret-" + name, size: CGSize(width: 720, height: 200), view)
        }
    }

    @Test func theNoticesOfEncryptedTexts() async throws {
        let tabs = [UnopenedTexts.Tab(id: UUID(), title: "SQL 1"), UnopenedTexts.Tab(id: UUID(), title: "Create the reporting role")]
        try await UnsavedWorkFixture.with { fixture in
            for isFinal in [false, true] {
                fixture.workspace.unopenedTexts = UnopenedTexts(tabs: tabs, isFinal: isFinal)
                for width in [720.0, 340.0] {
                    try await ViewSnapshot.write(
                        "unopened-texts-\(isFinal ? "final" : "locked")-\(Int(width))", size: CGSize(width: width, height: 130),
                        UnopenedTextsNotice(viewModel: fixture.workspace)
                    )
                }
            }
        }
    }

    @Test func theNoticeOfFormat() async throws {
        for width in [720.0, 340.0] {
            let notice = FormatRefusalNotice(notice: FormatNotice(reason: .routine, othersFormatted: true), driver: .mysql) {}
            try await ViewSnapshot.write("format-notice-\(Int(width))", size: CGSize(width: width, height: 70), notice)
        }
    }

    @Test func theSettings() async throws {
        for (name, style) in [("settings", EditorStyle()), ("settings-missing", EditorStyle(family: "Fira Code Berry", size: 16, tabWidth: 8, wrapsLines: false))] {
            try await ViewSnapshot.write(
                "editor-" + name, size: CGSize(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height),
                EditorSettingsView(settings: try settings(style))
            )
        }
    }
}
