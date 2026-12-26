import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Which rows a chart tab draws, when it offers others, and when it lets
/// them go.
@MainActor
@Suite("Chart tab")
struct ChartTabTests {
    private static let sql = "SELECT day, total FROM sales"

    /// Puts a result into the query tab as another run does, in place of the
    /// ones before.
    static func load(_ totals: [String], sql: String = sql, columns: [String] = ["day", "total"], in document: EditorDocument) async throws {
        document.loadSnapshotResults([(sql: sql, columns: columns, rows: totals.enumerated().map { ["day \($0.offset)", $0.element] })])
        for result in document.results { await result.buffer.waitUntilFinished() }
    }

    static func chart(in document: EditorDocument, _ totals: [String]) async throws -> ChartTabState {
        try await load(totals, in: document)
        let result = try #require(document.results.first)
        let state = ChartTabState(result, in: document, driver: .sqlite, pasteboard: .withUniqueName())
        state.model.start()
        await state.model.waitUntilLoaded()
        return state
    }

    private func wait(_ location: SourceLocation = #_sourceLocation, until isTrue: () -> Bool) async throws {
        let deadline = ContinuousClock.now + hangLimit
        while !isTrue(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(isTrue(), sourceLocation: location)
    }

    // MARK: Which rows

    @Test func theChartKeepsItsRowsUntilItTakesTheNewerOnes() async throws {
        let document = EditorDocument(title: "Sales")
        let state = try await Self.chart(in: document, ["1", "2"])
        #expect(state.source.name == "Result 1")
        #expect(state.source.title == "Sales")
        #expect(state.newerResult == nil)
        let id = state.id
        state.model.request.kind = .line
        await state.model.waitUntilLoaded()

        try await Self.load(["1", "2", "3"], in: document)
        #expect(state.source.rowCount == 2)
        #expect(state.model.chart?.points.count == 2)
        let newer = try #require(state.newerResult)
        #expect(state.offer(of: newer) == .runAgain(rowCount: 3))
        #expect(ChartText.words(for: .runAgain(rowCount: 3)) == "The query was run again and has 3 rows now.")

        state.take(newer)
        await state.model.waitUntilLoaded()
        #expect(state.id == id)
        #expect(state.source.rowCount == 3)
        #expect(state.model.chart?.points.count == 3)
        #expect(state.model.request.kind == .line)
        #expect(state.newerResult == nil)
    }

    @Test func rowsLoadedLaterAreOffered() async throws {
        let document = EditorDocument(title: "Sales")
        let state = try await Self.chart(in: document, ["1", "2"])
        let buffer = try #require(document.results.first).buffer
        buffer.append(AsyncThrowingStream { continuation in
            continuation.yield(.rows([[.text("day 2"), .text("3")]]))
            continuation.finish()
        })
        // The rows are still arriving.
        #expect(state.newerResult == nil)
        await buffer.waitUntilFinished()
        let newer = try #require(state.newerResult)
        #expect(newer.id == state.source.resultID)
        #expect(state.offer(of: newer) == .changed(rowCount: 3))
    }

    /// A saved edit leaves the number of rows as it was.
    @Test func changedRowsAreOffered() async throws {
        let document = EditorDocument(title: "Sales")
        let state = try await Self.chart(in: document, ["1", "2"])
        let buffer = try #require(document.results.first).buffer
        buffer.merge(changed: [0: [.text("day 0"), .text("9")]], removed: [], added: [])
        let newer = try #require(state.newerResult)
        #expect(state.offer(of: newer) == .changed(rowCount: 2))
        state.takeNewerResult()
        #expect(state.newerResult == nil)
    }

    /// The statement of the chart is found again where others were run
    /// before it.
    @Test func theSameStatementIsFoundInAnotherPlace() async throws {
        let document = EditorDocument(title: "Sales")
        let state = try await Self.chart(in: document, ["1"])
        let rows: [[String?]] = [["day 0", "2"]]
        document.loadSnapshotResults([
            (sql: "SELECT 1, 2", columns: ["day", "total"], rows: rows), (sql: Self.sql, columns: ["day", "total"], rows: rows),
        ])
        for result in document.results { await result.buffer.waitUntilFinished() }
        #expect(state.newerResult?.id == document.results.last?.id)
    }

    /// The time is that of the rows. A chart can be opened hours later, and
    /// of rows that were stored nobody knows it.
    @Test func theTimeIsThatOfTheRows() async throws {
        let ran = await ChartSamples.tab()
        #expect(ran.source.readAt == ObjectSamples.day)
        let stored = try await Self.chart(in: EditorDocument(title: "Sales"), ["1"])
        #expect(stored.source.readAt == nil)
    }

    /// Another statement now stands where the drawn one was.
    @Test func otherColumnsStartWithChoicesOfTheirOwn() async throws {
        let document = EditorDocument(title: "Sales")
        let state = try await Self.chart(in: document, ["1", "2"])
        state.model.request.combine = .maximum
        try await Self.load(["5"], sql: "SELECT shop, stock FROM shops", columns: ["shop", "stock"], in: document)
        let other = try #require(state.newerResult)
        #expect(state.offer(of: other) == .otherStatement)
        #expect(ChartText.words(for: .otherStatement) == "The query tab shows the result of another statement now.")
        state.take(other)
        #expect(state.newerResult == nil)
        #expect(state.source.statement == "SELECT shop, stock FROM shops")
        #expect(state.model.columns == ["shop", "stock"])
        #expect(state.model.request.combine != .maximum)
    }

    @Test func aResultWithoutRowsIsNotOffered() async throws {
        let document = EditorDocument(title: "Sales")
        let state = try await Self.chart(in: document, ["1"])
        try await Self.load([], in: document)
        #expect(state.newerResult == nil)
        #expect(document.results.first?.canBeCharted == false)
    }

    // MARK: Memory

    /// The rows of a large result must not live on in a tab that is closed,
    /// and the chart must not keep those of the query tab.
    @Test func theRowsGoWithTheTab() async throws {
        weak var closed: ResultChartModel?
        weak var query: EditorDocument?
        do {
            let document = EditorDocument(title: "Sales")
            let state = try await Self.chart(in: document, ["1", "2"])
            closed = state.model
            query = document
            state.close()
            #expect(!state.model.hasRows)
        }
        try await wait { closed == nil && query == nil }
    }

    @Test func takingANewerResultLetsTheOlderRowsGo() async throws {
        let document = EditorDocument(title: "Sales")
        let state = try await Self.chart(in: document, ["1", "2"])
        let older = state.model
        state.takeNewerResult()
        #expect(state.model === older)
        try await Self.load(["3"], in: document)
        state.takeNewerResult()
        #expect(!older.hasRows)
        #expect(state.model.hasRows)
        #expect(state.source.rowCount == 1)
    }

    /// Every tab ends with the connection.
    @Test func theRowsGoWithTheConnection() async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.newEditorTab(text: Self.sql, title: "Sales")
        guard case .editor(let document)? = vm.activeTab else { throw DriverError.notConnected }
        try await Self.load(["1", "2"], in: document)
        vm.openChart(of: try #require(document.results.first), in: document)
        guard case .chart(let state)? = vm.activeTab else { throw DriverError.notConnected }
        #expect(state.model.hasRows)
        vm.disconnect()
        #expect(vm.tabs.isEmpty)
        #expect(!state.model.hasRows)
    }

    @Test func aChartWithoutItsQueryTabStays() async throws {
        let state = try await Self.chart(in: EditorDocument(title: "Sales"), ["1", "2"])
        #expect(state.newerResult == nil)
        #expect(state.model.canCopy)
    }

    // MARK: In the workspace

    @Test func aResultHasOneChartTab() async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.newEditorTab(text: Self.sql, title: "Sales")
        guard case .editor(let document)? = vm.activeTab else { throw DriverError.notConnected }
        #expect(vm.visualizeResult == nil)
        try await Self.load(["1", "2"], in: document)
        let visualize = try #require(vm.visualizeResult)
        visualize()

        #expect(vm.tabs.map(\.title) == ["Sales", "Sales – Chart"])
        guard case .chart(let state)? = vm.activeTab else { throw DriverError.notConnected }
        #expect(vm.openTabsSnapshot()?.panes.map(\.kind) == ["chart"])
        #expect(vm.visualizeResult == nil)
        await state.model.waitUntilLoaded()
        #expect(SaveCommand(activeTab: vm.activeTab, hasSession: false) == .saveChart(isEnabled: true))

        vm.activeTabID = WorkspaceTab.editor(document).id
        visualize()
        #expect(vm.tabs.count == 2)
        #expect(vm.activeTabID == WorkspaceTab.chart(state).id)

        // The chart outlives the query it was made from, not its own tab.
        vm.closeTab(id: WorkspaceTab.editor(document).id)
        #expect(state.model.hasRows)
        vm.closeTab(id: WorkspaceTab.chart(state).id)
        #expect(!state.model.hasRows)
    }

    /// The main window can be behind the one that somebody works in, or
    /// closed.
    @Test(arguments: [false, true])
    func aChartOpensInTheWindowOfItsQueryTab(_ isMainWindowClosed: Bool) async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.newEditorTab(text: "SELECT 1", title: "Other")
        let other = vm.activeTabID
        vm.newEditorTab(text: Self.sql, title: "Sales")
        guard case .editor(let document)? = vm.activeTab else { throw DriverError.notConnected }
        try await Self.load(["1", "2"], in: document)
        let query = WorkspaceTab.editor(document).id
        vm.detachTab(query)
        var shown: [String] = []
        vm.showDetachedTab = { shown.append($0) }
        if isMainWindowClosed { vm.closeWorkspace() }

        let result = try #require(document.results.first)
        vm.open(from: query) { vm.openChart(of: result, in: document) }
        let chart = try #require(vm.tabs.last)
        guard case .chart = chart else { throw DriverError.notConnected }
        #expect(vm.detachedTabIDs == [query, chart.id])
        #expect(shown == [chart.id])
        #expect(vm.activeTabID == other)
        #expect(!vm.groups.contains { $0.tabIDs.contains(chart.id) })

        // Asked for again, the same tab comes to the front.
        vm.open(from: query) { vm.openChart(of: result, in: document) }
        #expect(shown == [chart.id, chart.id])
        #expect(vm.tabs.count == 3)
        vm.closeDetachedTab(chart.id)
        vm.closeDetachedTab(query)
    }

    // MARK: Words and picture

    @Test func theLineAtTheBottomSaysWhetherRowsAreMissing() async {
        let all = await ChartSamples.tab(), first = await ChartSamples.tab(isCutOff: true)
        #expect(ChartText.rows(of: all.source) == "All 37 rows")
        #expect(ChartText.rows(of: first.source) == "First 37 rows")
        #expect(ChartText.origin(of: all.source) == "Result 1 of “Revenue by month”")
        let one = await ChartSamples.tab([[.text("a"), .text("b"), .int(1), .null]])
        #expect(ChartText.rows(of: one.source) == "1 row")
    }

    /// It stands where the origin of the rows is said, which has to come back.
    @Test func aMessageGoesAfterATime() async throws {
        let message = PassingMessage()
        message.say("Picture copied.")
        #expect(message.text == "Picture copied.")
        try await wait { message.text == nil }
        message.say("No room", isFailure: true)
        message.clear()
        #expect(message.text == nil)
    }

    @Test func theCopyCommandTakesThePicture() async throws {
        let state = await ChartSamples.tab()
        let provider = try #require(state.model.pictureToCopy().first)
        #expect(provider.registeredTypeIdentifiers == ["public.png"])
        #expect(state.model.message == "Picture copied.")
    }
}
