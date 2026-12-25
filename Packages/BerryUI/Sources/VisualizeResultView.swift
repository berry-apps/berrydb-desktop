import AppKit
import BerryDriverKit
import Charts
import Observation
import SwiftUI

/// The state of Visualize Result: what is asked for, the chart made from it
/// off the main actor, and the picture of it.
@MainActor
@Observable
final class ResultChartModel {
    let columns: [String]
    /// Whether the result may have more rows than were loaded.
    let isCutOff: Bool
    var request: ResultChart.Request {
        didSet { if request != oldValue { load() } }
    }

    /// Nil until the first chart is made. While a later one is made, the
    /// one before it stays.
    private(set) var chart: ResultChart?
    /// The request `chart` was made for.
    private(set) var drawn: ResultChart.Request
    private(set) var isLoading = false
    /// What the last copy or save did.
    private(set) var message: String?
    @ObservationIgnored private let rows: [[BerryValue]]
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(columns: [ColumnMeta], rows: [[BerryValue]], isCutOff: Bool, pasteboard: NSPasteboard = .general) {
        self.columns = columns.map(\.name)
        self.rows = rows
        self.isCutOff = isCutOff
        self.pasteboard = pasteboard
        let first = Self.firstRequest(columnCount: columns.count, rows: rows)
        request = first
        drawn = first
        load()
    }

    /// The first column with a number as Y and another one as X. Rows that
    /// share an X value are added up, as a line through each of them says
    /// little; a result without a number is counted.
    static func firstRequest(columnCount: Int, rows: [[BerryValue]]) -> ResultChart.Request {
        let sample = rows.prefix(1000)
        let numeric = (0 ..< columnCount).first { column in
            sample.contains { column < $0.count && $0[column].numericValue != nil }
        }
        guard columnCount > 1 else { return .init(kind: .histogram, x: 0, y: 0) }
        let y = numeric ?? 1
        let x = y == 0 ? 1 : 0
        var seen = Set<BerryValue>()
        let repeats = sample.contains { x < $0.count && !seen.insert($0[x]).inserted }
        return .init(x: x, y: y, combine: numeric == nil ? .count : repeats ? .sum : .none)
    }

    var hasRows: Bool { !rows.isEmpty && !columns.isEmpty }
    var canCopy: Bool { chart?.points.isEmpty == false }

    func load() {
        loading?.cancel()
        guard hasRows else { return }
        isLoading = true
        message = nil
        loading = Task { [request, rows] in
            let made = await Self.make(request, rows: rows)
            guard !Task.isCancelled, let made else { return }
            chart = made
            drawn = request
            isLoading = false
        }
    }

    /// Stops the work of a sheet that is closed.
    func cancel() { loading?.cancel() }

    func waitUntilLoaded() async { await loading?.value }

    /// Off the main actor: 100,000 rows take a moment.
    private nonisolated static func make(_ request: ResultChart.Request, rows: [[BerryValue]]) async -> ResultChart? {
        ResultChart.make(request, rows: rows)
    }

    // MARK: Picture

    /// The chart as on the screen, with its title and its notices, on white
    /// and at twice the size, so that it reads in a document of either
    /// appearance.
    func picture() -> Data? {
        guard let chart, canCopy else { return nil }
        let card = ResultChartCard(chart: chart, request: drawn, columns: columns, isCutOff: isCutOff)
            .padding(16)
            .frame(width: 800, height: 500)
            .background(Color.white)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 2
        return renderer.cgImage.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }

    func copyPicture() {
        guard let png = picture() else { return say(L("The picture could not be made.")) }
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        say(L("Picture copied."))
    }

    /// `chooseFile` shows the save panel and returns nil when it is
    /// cancelled.
    func savePicture(chooseFile: @MainActor () -> URL? = { ExportPanel.chooseFile(named: "chart", fileExtension: "png") }) {
        guard let png = picture() else { return say(L("The picture could not be made.")) }
        guard let url = chooseFile() else { return }
        do {
            try png.write(to: url, options: .atomic)
            say(L("Picture saved."))
        } catch {
            say(error.localizedDescription)
        }
    }

    private func say(_ text: String) {
        message = text
        NSAccessibility.announce(text)
    }
}

/// Visualize Result: a chart of the rows a result holds, in a sheet like
/// `DDLSheet`. It never runs the query again.
struct VisualizeResultView: View {
    private let onClose: () -> Void
    @State private var model: ResultChartModel

    init(columns: [ColumnMeta], rows: [[BerryValue]], isCutOff: Bool, onClose: @escaping () -> Void) {
        self.onClose = onClose
        _model = State(initialValue: ResultChartModel(columns: columns, rows: rows, isCutOff: isCutOff))
    }

    init(model: ResultChartModel, onClose: @escaping () -> Void) {
        self.onClose = onClose
        _model = State(initialValue: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("Visualize Result")).font(.headline).padding()
            Divider()
            if model.hasRows {
                controls
                content.padding()
            } else {
                unavailable(L("This result has no rows to draw."))
            }
            Divider()
            footer
        }
        .frame(minWidth: 640, minHeight: 520)
        .onDisappear { model.cancel() }
    }

    private var isHistogram: Bool { model.request.kind == .histogram }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L("Chart type"), selection: $model.request.kind) {
                ForEach(ResultChart.Kind.allCases) { Text(ResultChartText.name($0)).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            HStack(spacing: 16) {
                columnPicker(L("X"), selection: $model.request.x).disabled(isHistogram)
                columnPicker(isHistogram ? L("Value") : L("Y"), selection: $model.request.y)
                Picker(L("Split by"), selection: $model.request.split) {
                    Text(L("None")).tag(Int?.none)
                    ForEach(model.columns.indices, id: \.self) { Text(model.columns[$0]).tag(Int?.some($0)) }
                }
                Picker(L("Combine"), selection: $model.request.combine) {
                    ForEach(ResultChart.Combine.allCases) { Text(ResultChartText.name($0)).tag($0) }
                }
                .disabled(isHistogram)
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
    }

    private func columnPicker(_ title: String, selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            ForEach(model.columns.indices, id: \.self) { Text(model.columns[$0]).tag($0) }
        }
    }

    @ViewBuilder private var content: some View {
        if let chart = model.chart {
            if chart.points.isEmpty {
                VStack(spacing: 8) {
                    unavailable(L("No row has a value in the chosen columns. Choose other columns, or Count to count rows."))
                    ResultChartNotices(chart: chart, isCutOff: model.isCutOff)
                }
            } else {
                ResultChartCard(chart: chart, request: model.drawn, columns: model.columns, isCutOff: model.isCutOff)
                    .opacity(model.isLoading ? 0.4 : 1)
                    .overlay { if model.isLoading { ProgressView().controlSize(.small) } }
            }
        } else {
            ProgressView(L("Drawing the chart…")).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func unavailable(_ reason: String) -> some View {
        ContentUnavailableView(L("Nothing to draw"), systemImage: "chart.bar", description: Text(reason))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack {
            if let message = model.message {
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(L("Copy as Picture")) { model.copyPicture() }
                .keyboardShortcut("c", modifiers: .command)
                .disabled(!model.canCopy)
            Button(L("Save as PNG…")) { model.savePicture() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!model.canCopy)
            Button(L("Close")) { onClose() }
                .keyboardShortcut(.cancelAction)
        }
        .padding()
    }
}

/// What a reader has to know before trusting a chart, under it.
private struct ResultChartNotices: View {
    let chart: ResultChart
    let isCutOff: Bool

    var body: some View {
        let notices = ResultChartText.notices(for: chart, isCutOff: isCutOff)
        if !notices.isEmpty {
            Label(notices.joined(separator: " · "), systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A chart with its title and its notices: what the sheet shows and what
/// the picture holds, so that neither can say less than the other.
struct ResultChartCard: View {
    let chart: ResultChart
    let request: ResultChart.Request
    let columns: [String]
    let isCutOff: Bool

    /// The groups of the legend. A chart that is not split has one without
    /// a name, and its legend is hidden.
    private var groups: [String] { chart.series.isEmpty ? [""] : chart.series }
    private var usesCategories: Bool { request.kind == .bar || request.kind == .histogram || chart.scale == .category }
    private var xTitle: String {
        request.kind == .histogram ? name(request.y) : name(request.x)
    }

    private var yTitle: String { ResultChartText.measure(request, columns: columns) }
    private var groupTitle: String { request.split.map(name) ?? "" }
    /// A symbol on every point of a long line would hide the line.
    private var showsSymbols: Bool { request.kind != .line || chart.points.count <= 200 }

    private func name(_ column: Int) -> String { column < columns.count ? columns[column] : "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ResultChartText.title(request, columns: columns)).font(.headline)
            plot
                .chartForegroundStyleScale(domain: groups)
                .chartSymbolScale(domain: groups)
                .chartLineStyleScale(domain: groups)
                .chartLegend(chart.series.isEmpty ? .hidden : .visible)
                .chartXAxisLabel(xTitle)
                .chartYAxisLabel(yTitle)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(ResultChartText.summary(of: chart, request: request, columns: columns, isCutOff: isCutOff))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ResultChartNotices(chart: chart, isCutOff: isCutOff)
        }
    }

    /// An axis of categories keeps the order of `categories` and names at
    /// most twelve of them, which is what fits under a chart. The marks are
    /// chosen among the automatic ones: on macOS 27.3 an axis of text did
    /// not keep to the values given to `AxisMarks`, it marked every
    /// category and drew each name as an ellipsis.
    @ViewBuilder private var plot: some View {
        let marks = Chart(Array(chart.points.enumerated()), id: \.offset) { mark($0.element) }
        if usesCategories {
            let step = max(1, (chart.categories.count + 11) / 12)
            let named = Set(stride(from: 0, to: chart.categories.count, by: step).map { chart.categories[$0] })
            marks
                .chartXScale(domain: chart.categories)
                .chartXAxis {
                    AxisMarks { value in
                        if let name = value.as(String.self), named.contains(name) {
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel(collisionResolution: .disabled)
                        }
                    }
                }
        } else {
            marks
        }
    }

    @ChartContentBuilder
    private func mark(_ point: ResultChart.Point) -> some ChartContent {
        if usesCategories {
            shape(point, x: .value(xTitle, point.label))
        } else if chart.scale == .date {
            shape(point, x: .value(xTitle, Date(timeIntervalSince1970: point.position)))
        } else {
            shape(point, x: .value(xTitle, point.position))
        }
    }

    /// Colour is never the only thing that tells two groups apart: points
    /// differ in their symbol, lines also in their dashes, and each bar
    /// carries the symbol of its group above it.
    @ChartContentBuilder
    private func shape<X: Plottable>(_ point: ResultChart.Point, x: PlottableValue<X>) -> some ChartContent {
        let y = PlottableValue.value(yTitle, point.y)
        let group = PlottableValue.value(groupTitle, groups[point.series])
        let label = ResultChartText.label(of: point, in: chart)
        switch request.kind {
        case .bar, .histogram:
            BarMark(x: x, y: y)
                .foregroundStyle(by: group)
                .position(by: group)
                .accessibilityLabel(label)
            if !chart.series.isEmpty {
                PointMark(x: x, y: y)
                    .foregroundStyle(by: group)
                    .symbol(by: group)
                    .position(by: group)
                    .offset(y: -8)
                    .accessibilityHidden(true)
            }
        case .line:
            LineMark(x: x, y: y)
                .foregroundStyle(by: group)
                .lineStyle(by: group)
                .symbol(by: group)
                .symbolSize(showsSymbols ? 30 : 0)
                .accessibilityLabel(label)
        case .scatter:
            PointMark(x: x, y: y)
                .foregroundStyle(by: group)
                .symbol(by: group)
                .accessibilityLabel(label)
        }
    }
}
