import AppKit
import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// The result a chart is made from, as it was when the chart was opened.
struct ChartSource: Equatable {
    let resultID: EditorResult.ID
    /// The title of the query tab.
    let title: String
    /// What the query tab calls the result.
    let name: String
    /// The start of the statement on one line, without passwords.
    let statement: String
    let rowCount: Int
    /// The result may have more rows than were loaded.
    let isCutOff: Bool
    let takenAt: Date
}

/// The tab of a chart. It holds the rows it was opened with, so another run
/// in the query tab does not change it, and lets them go when it is closed.
/// It never runs a statement.
@MainActor
@Observable
public final class ChartTabState: Identifiable {
    /// Stays the same when the chart takes another result.
    public let id = UUID()
    private(set) var source: ChartSource
    private(set) var model: ResultChartModel

    /// Not kept alive: the rows of its results would be too.
    @ObservationIgnored private weak var document: EditorDocument?
    @ObservationIgnored private let driver: DriverID?
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let now: @MainActor () -> Date

    init(
        _ result: EditorResult, in document: EditorDocument, driver: DriverID?, pasteboard: NSPasteboard = .general,
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.document = document
        self.driver = driver
        self.pasteboard = pasteboard
        self.now = now
        source = Self.describe(result, in: document, driver: driver, at: now())
        model = ResultChartModel(
            columns: result.buffer.columns, rows: result.buffer.rows, isCutOff: result.mayHaveMoreRows, pasteboard: pasteboard
        )
    }

    private static func describe(_ result: EditorResult, in document: EditorDocument, driver: DriverID?, at date: Date) -> ChartSource {
        ChartSource(
            resultID: result.id, title: document.title, name: document.name(of: result), statement: result.label(driver: driver),
            rowCount: result.buffer.rowCount, isCutOff: result.mayHaveMoreRows, takenAt: date
        )
    }

    func shows(_ result: EditorResult) -> Bool { source.resultID == result.id }

    /// The result of the query tab to take instead of the one that is drawn:
    /// the same one with other rows, or after another run the one of the same
    /// statement or in the same place. Nil while a statement runs, since its
    /// rows are still arriving.
    var newerResult: EditorResult? {
        guard let document, !document.isRunning else { return nil }
        if let same = document.results.first(where: { $0.id == source.resultID }) {
            let hasOtherRows = same.buffer.rowCount != source.rowCount
            return hasOtherRows && same.canBeCharted ? same : nil
        }
        let drawable = document.results.filter(\.canBeCharted)
        let repeated = drawable.first { $0.label(driver: driver) == source.statement }
        return repeated ?? drawable.first { document.name(of: $0) == source.name }
    }

    /// Draws what `newerResult` is by now.
    func takeNewerResult() {
        if let newer = newerResult { take(newer) }
    }

    /// Draws `result` from now on. The choices stay where the result has the
    /// same columns.
    func take(_ result: EditorResult) {
        guard let document else { return }
        let columns = result.buffer.columns
        let next = ResultChartModel(
            columns: columns, rows: result.buffer.rows, isCutOff: result.mayHaveMoreRows, pasteboard: pasteboard
        )
        if columns.map(\.name) == model.columns { next.request = model.request }
        model.close()
        model = next
        source = Self.describe(result, in: document, driver: driver, at: now())
        next.start()
    }

    /// Lets the rows go.
    func close() { model.close() }
}

extension EditorResult {
    /// There are rows to draw, and no more of them are arriving. Those of a
    /// plan are not data.
    var canBeCharted: Bool {
        guard plan == nil, buffer.rowCount > 0 else { return false }
        return buffer.state != .running && !buffer.isAppending
    }
}

extension EditorDocument {
    /// What the tab of `result` is called in the results pane.
    func name(of result: EditorResult) -> String {
        let entry = resultSets.first { $0.result.id == result.id }
        return L("Result \(entry?.number ?? 1)")
    }
}

extension WorkspaceViewModel {
    /// Opens a chart of a result, or shows the one that is open. It takes
    /// the rows that were loaded since.
    func openChart(of result: EditorResult, in document: EditorDocument) {
        for case .chart(let state) in tabs where state.shows(result) {
            if state.newerResult?.id == result.id { state.take(result) }
            activeTabID = WorkspaceTab.chart(state).id
            return
        }
        let state = ChartTabState(result, in: document, driver: session?.config.driver)
        let opened = WorkspaceTab.chart(state)
        openTab(opened)
        logWorkspaceAction("tab_opened", description: "Opened tab \"\(opened.title)\"")
        state.model.start()
    }

    /// Opens a chart of the result that is shown in the active query tab.
    /// Nil when there is none to draw.
    var visualizeResult: (() -> Void)? {
        guard case .editor(let document) = activeTab, case .result(let id) = document.shownTab,
              document.results.first(where: { $0.id == id })?.canBeCharted == true else { return nil }
        // The menu keeps the closure for a while, and must not keep the rows.
        return { [weak self, weak document] in
            guard let document, let result = document.results.first(where: { $0.id == id }) else { return }
            self?.openChart(of: result, in: document)
        }
    }
}
