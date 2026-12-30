import AppKit
import BerryDriverKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The signs that tell states apart without their colors.
@MainActor
@Suite("State marks")
struct StateMarkTests {
    @Test func everyStatementStateHasItsOwnShapeAndName() {
        #expect(Set(StatusMark.allCases.map(\.symbolName)).count == StatusMark.allCases.count)
        #expect(Set(StatusMark.allCases.map(\.label)).count == StatusMark.allCases.count)
        for mark in StatusMark.allCases {
            #expect(NSImage(systemSymbolName: mark.symbolName, accessibilityDescription: nil) != nil)
        }
        let states: [ExecutedStatement.Status?] = [.success, .failed, .cancelled, .notCarriedOut, .unconfirmed, nil]
        #expect(states.map { StatusMark($0) } == [.succeeded, .failed, .stopped, .stopped, .uncertain, .failed])
    }

    /// A write whose answer was lost was not stopped, and its error says that
    /// the outcome is open.
    @Test func theHistorySaysStoppedOnlyOfAStoppedStatement() {
        func entry(_ status: ExecutedStatement.Status, error: String?) -> QueryHistoryEntry {
            QueryHistoryEntry(
                profileID: nil, sql: "UPDATE t SET a = 1", startedAt: Date(timeIntervalSince1970: 0), durationMS: 1,
                status: status.rawValue, errorMessage: error
            )
        }
        #expect(HistoryView.note(on: entry(.unconfirmed, error: nil)) == stopNote(.unconfirmed))
        #expect(HistoryView.note(on: entry(.unconfirmed, error: "The outcome is not known.")) == nil)
        #expect(HistoryView.note(on: entry(.failed, error: "no")) == nil)
    }

    // MARK: Contrast

    /// Every second row of a dark table is a transparent white on the window.
    private func luminance(_ color: NSColor, _ look: NSAppearance.Name) throws -> CGFloat {
        var rgb: NSColor?
        let appearance = try #require(NSAppearance(named: look))
        appearance.performAsCurrentDrawingAppearance {
            let ground = NSColor.textBackgroundColor.usingColorSpace(.sRGB)
            let top = color.usingColorSpace(.sRGB)
            rgb = top.flatMap { ground?.blended(withFraction: $0.alphaComponent, of: $0.withAlphaComponent(1)) }
        }
        let found = try #require(rgb)
        let linear = [found.redComponent, found.greenComponent, found.blueComponent].map { part -> CGFloat in
            part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }

    private func contrast(_ color: NSColor, _ ground: NSColor, _ look: NSAppearance.Name) throws -> CGFloat {
        let (one, other) = (try luminance(color, look), try luminance(ground, look))
        return (max(one, other) + 0.05) / (min(one, other) + 0.05)
    }

    /// An increased contrast is asked for by its name, since macOS gives it to
    /// a view only while the switch is on.
    @Test(arguments: [
        (NSAppearance.Name.aqua, NSAppearance.Name.aqua), (.darkAqua, .darkAqua),
        (.aqua, .accessibilityHighContrastAqua), (.darkAqua, .accessibilityHighContrastDarkAqua),
    ])
    func colorsAreReadable(look: NSAppearance.Name, named: NSAppearance.Name) throws {
        let rows = NSColor.alternatingContentBackgroundColors
        for shades in [EditableCellField.changedShades, EditableCellField.quietShades] + StatusMark.allCases.map(\.shades) {
            let color = EditorColors.text(light: shades.light, dark: shades.dark, in: named)
            for ground in rows + [.windowBackgroundColor, .textBackgroundColor, .unemphasizedSelectedContentBackgroundColor] {
                let found = try contrast(color, ground, look)
                #expect(found >= 4.5, "\(String(shades.light, radix: 16)) on \(ground) in \(look.rawValue): \(found)")
            }
        }
    }

    /// As it is drawn: the color of the strokes against the window behind them.
    @Test(arguments: ViewSnapshot.Look.allCases)
    func aProblemIsReadable(look: ViewSnapshot.Look) async throws {
        let label = ProblemLabel("The server is not there.").frame(maxWidth: .infinity, maxHeight: .infinity)
        let picture = try await ViewSnapshot.picture(of: label, size: CGSize(width: 220, height: 24), look: look)
        let name = try #require(look.appearance?.name), ground = try #require(picture.colorAt(x: 0, y: 0))
        var colors: Set<NSColor> = []
        for x in 0..<picture.pixelsWide {
            for y in 0..<picture.pixelsHigh { if let color = picture.colorAt(x: x, y: y) { colors.insert(color) } }
        }
        let strongest = try colors.map { try contrast($0, ground, name) }.max() ?? 0
        #expect(strongest >= 4.5, "\(look.rawValue): \(strongest)")
    }

    // MARK: Grid

    private static let setup = [
        "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, note TEXT)",
        "INSERT INTO t VALUES (1, 'one', NULL), (2, 'two', 'b'), (3, 'three', NULL)",
    ]

    private func cell(_ table: GridTableView, _ row: Int, _ column: Int) throws -> EditableCellField {
        try #require(table.view(atColumn: column, row: row, makeIfNecessary: true) as? EditableCellField)
    }

    private func isStruck(_ cell: EditableCellField) -> Bool {
        guard !cell.stringValue.isEmpty else { return false }
        return cell.attributedStringValue.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) != nil
    }

    @Test func editsAreMarkedAndReadAloud() async throws {
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 1, column: 1, text: "changed")
            grid.stageNull(row: 1, column: 2)
            grid.stageDeleteRows([0])
            grid.addInsertRow()
            try await GridWindow.show(grid) { _, table in
                let changed = try cell(table, 1, 1), null = try cell(table, 1, 2), other = try cell(table, 2, 2)
                #expect(changed.marks.isChanged && changed.accessibilityLabel() == L("Changed"))
                #expect(null.stringValue == "NULL" && null.marks.isChanged)
                #expect(other.stringValue == "NULL" && other.marks == GridCellMarks() && other.accessibilityLabel() != L("Changed"))
                let deleted = try cell(table, 0, 1)
                #expect(isStruck(deleted) && !deleted.isEditable && deleted.accessibilityLabel() == L("Marked for deletion"))
                #expect(!isStruck(changed))
                let first = try cell(table, 3, 0), second = try cell(table, 3, 1)
                #expect(first.marks.startsNewRow && !second.marks.startsNewRow && second.accessibilityLabel() == L("New row"))
                // The signs are not in what is copied or edited.
                #expect(changed.stringValue == "changed" && deleted.stringValue == "one")
                grid.discard()
                try await GridWindow.untilShown { table.numberOfRows == 3 }
                for row in 0..<3 {
                    for column in 0..<3 {
                        let shown = try cell(table, row, column)
                        #expect(shown.marks == GridCellMarks() && !isStruck(shown) && shown.isEditable)
                    }
                }
            }
        }
    }

    /// Cells are used again for other rows while scrolling.
    @Test func aCellUsedAgainLosesItsMarks() {
        let cell = EditableCellField(labelWithString: "")
        cell.frame = NSRect(x: 0, y: 0, width: 100, height: 20)
        let plain = cell.cell?.drawingRect(forBounds: cell.bounds)
        cell.show("a", isPlaceholder: false, marks: GridCellMarks(startsNewRow: true, isInNewRow: true))
        #expect(cell.cell?.drawingRect(forBounds: cell.bounds) != plain)
        #expect(cell.subviews.contains { !$0.isHidden })
        cell.show("b", isPlaceholder: false, marks: GridCellMarks(isDeleted: true))
        #expect(isStruck(cell) && cell.subviews.allSatisfy(\.isHidden))
        cell.show("c", isPlaceholder: false, marks: GridCellMarks())
        #expect(!isStruck(cell) && cell.textColor == .labelColor && cell.stringValue == "c")
        #expect(cell.cell?.drawingRect(forBounds: cell.bounds) == plain)
    }

    @Test func aSelectedRowKeepsItsMarks() {
        let cell = EditableCellField(labelWithString: "")
        cell.show("a", isPlaceholder: false, marks: GridCellMarks(isChanged: true))
        cell.backgroundStyle = .emphasized
        #expect(cell.textColor == .alternateSelectedControlTextColor)
        cell.show("NULL", isPlaceholder: true, marks: GridCellMarks(isChanged: true))
        #expect(cell.textColor == .alternateSelectedControlTextColor && cell.subviews.contains { !$0.isHidden })
        cell.backgroundStyle = .normal
        #expect(cell.textColor != .alternateSelectedControlTextColor)
    }
}

@MainActor
@Suite("State mark pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct StateMarkPictures {
    @Test func grid() async throws {
        let setup = [
            "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, note TEXT)",
            "INSERT INTO t VALUES (1, 'one', NULL), (2, 'two', 'b'), (3, 'three', NULL), (4, 'four', 'd'), (5, 'five', 'e'), (6, 'six', NULL)",
        ]
        try await SQLiteGridFixture.with(setup) { fixture in
            let grid = try await fixture.openTable()
            for row in [1, 4] {
                grid.stageEdit(row: row, column: 1, text: "changed")
                grid.stageNull(row: row, column: 2)
            }
            grid.stageDeleteRows([0, 3])
            grid.pasteRows("8\teight\t\n9\tnine\tx")
            let view = GridWindow.tab(of: grid)
            for (name, isFocused) in [("grid", false), ("grid-selected", true)] {
                try await ViewSnapshot.write(name, size: CGSize(width: 560, height: 300), settle: .milliseconds(400), prepare: { host in
                    let table = try #require(GridWindow.table(in: host))
                    table.selectRowIndexes(isFocused ? [3, 4, 6] : [], byExtendingSelection: false)
                    table.enumerateAvailableRowViews { row, _ in row.isEmphasized = isFocused }
                }, view)
            }
        }
    }

    /// A changed row beside its details, which show what it held before.
    @Test func rowDetails() async throws {
        let setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, note TEXT)", "INSERT INTO t VALUES (1, 'one', NULL), (2, 'two', 'b')"]
        try await SQLiteGridFixture.with(setup) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 1, column: 1, text: "changed")
            grid.stageNull(row: 1, column: 2)
            grid.isRowInspectorOpen = true
            let view = GridWindow.tab(of: grid)
            try await ViewSnapshot.write("row-details", size: CGSize(width: 820, height: 340), settle: .milliseconds(400), prepare: { host in
                let table = try #require(GridWindow.table(in: host))
                table.selectRowIndexes([1], byExtendingSelection: false)
                try await Task.sleep(for: .milliseconds(300))
            }, view)
        }
    }

    @Test func history() async throws {
        let states: [ExecutedStatement.Status] = [.success, .failed, .cancelled, .notCarriedOut, .unconfirmed]
        let entries = states.enumerated().map { index, status in
            QueryHistoryEntry(
                profileID: nil, sql: "UPDATE orders SET state = 'paid' WHERE id = \(index)", startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                durationMS: 12, status: status.rawValue, rowCount: status == .success ? 1 : nil,
                errorMessage: status == .failed ? "relation \"orders\" does not exist" : nil
            )
        }
        let view = HistoryView(entries: entries, hasMore: false, onSearch: { _ in }, onLoadMore: {}, onInsert: { _ in }, onClear: {}, onClose: {})
        try await ViewSnapshot.write("history", size: CGSize(width: 620, height: 380), view)
    }

    @Test func symbols() async throws {
        let list = VStack(alignment: .leading, spacing: 8) {
            ForEach(StatusMark.allCases, id: \.self) { mark in
                HStack {
                    StatusSymbol(mark: mark)
                    Text(verbatim: mark.label).foregroundStyle(mark.color)
                }
            }
        }
        try await ViewSnapshot.write("symbols", size: CGSize(width: 220, height: 150), list)
    }

    @Test func problem() async throws {
        let label = ProblemLabel("The database could not be checked. The connection was closed before the server had answered.").padding()
        try await ViewSnapshot.write("problem-label", size: CGSize(width: 320, height: 80), label)
    }
}
