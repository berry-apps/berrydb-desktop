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
        didSet {
            let wanted = request.normalized
            if request != wanted { request = wanted }
            if request != oldValue { load() }
        }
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
    }

    /// Bars of the first number after the first column, over that column:
    /// in `SELECT year, count(*)` both are numbers, and the year is what
    /// the counts belong to. A result whose only number is its first column
    /// draws it over the second, and one without a number is counted.
    static func firstRequest(columnCount: Int, rows: [[BerryValue]]) -> ResultChart.Request {
        guard columnCount > 1 else { return .init(kind: .histogram, x: 0, y: 0) }
        let sample = rows.prefix(1000)
        func holdsNumbers(_ column: Int) -> Bool {
            sample.contains { column < $0.count && $0[column].numericValue != nil }
        }
        if let y = (1 ..< columnCount).first(where: holdsNumbers) { return .init(x: 0, y: y, combine: .sum) }
        return holdsNumbers(0) ? .init(x: 1, y: 0, combine: .sum) : .init(x: 0, y: 1, combine: .count)
    }

    var hasRows: Bool { !rows.isEmpty && !columns.isEmpty }
    var canCopy: Bool { chart?.points.isEmpty == false }

    /// The first chart. A view makes its model each time its parent is
    /// drawn again and keeps only the first, so the rows are not read when
    /// a model is made but when its sheet appears.
    func start() {
        if chart == nil, loading == nil { load() }
    }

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
        .task { model.start() }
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
                    // A bar always stands for all rows of its X value.
                    ForEach(ResultChart.Combine.allCases.filter { $0 != .none || model.request.kind != .bar }) {
                        Text(ResultChartText.name($0)).tag($0)
                    }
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

    private func name(_ column: Int) -> String { column < columns.count ? columns[column] : "" }

    /// A symbol and a line pattern for each of the `seriesLimit` groups, so
    /// that no two of them look alike without colour. The symbols and the
    /// patterns Swift Charts chooses itself start again after the seventh
    /// and the fifth group, together with its colours (seen on macOS 27.3).
    private static let symbols: [AnyChartSymbolShape] = {
        let filled: [BasicChartSymbolShape] = [.circle, .square, .triangle, .diamond, .pentagon, .plus, .cross, .asterisk]
        let outlined: [BasicChartSymbolShape] = [.circle, .square, .triangle, .diamond]
        return filled.map { AnyChartSymbolShape($0) } + outlined.map { AnyChartSymbolShape($0.strokeBorder(lineWidth: 1.5)) }
    }()
    private static let dashes: [[CGFloat]] = [
        [], [6, 3], [2, 2], [10, 3, 2, 3], [1, 4], [12, 4], [6, 2, 2, 2, 2, 2], [3, 6], [14, 2, 2, 2], [1, 1], [8, 8], [4, 2, 1, 2, 1, 2],
    ]

    /// Totals of nine digits are common, and the axis would write them as
    /// 1.5E8.
    private static let amount = FloatingPointFormatStyle<Double>.number.notation(.compactName).precision(.significantDigits(1 ... 4))

    /// The points in the order Swift Charts is to meet them. The bars of
    /// one X value stand side by side in the order in which their groups
    /// first appear, so bars go group by group, as the legend lists them.
    private var ordered: [ResultChart.Point] {
        guard request.kind == .bar || request.kind == .histogram else { return chart.points }
        return chart.points.enumerated().sorted { ($0.element.series, $0.offset) < ($1.element.series, $1.offset) }.map(\.element)
    }

    /// The points of a line that carry the symbol of their group: every one
    /// on a short line, and about ten along a long one, where a symbol on
    /// each point would hide the line.
    private var symbolPlaces: Set<Int> {
        guard request.kind == .line, chart.points.count > 200 else { return Set(chart.points.indices) }
        var places = Array(repeating: [Int](), count: groups.count)
        for (offset, point) in chart.points.enumerated() { places[point.series].append(offset) }
        var marked = Set<Int>()
        for group in places {
            for index in stride(from: 0, to: group.count, by: max(1, group.count / 10)) { marked.insert(group[index]) }
        }
        return marked
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ResultChartText.title(request, columns: columns)).font(.headline)
            GeometryReader { geometry in
                plot(letters: max(20, (Double(geometry.size.width) - 40) / 6.5))
                    .chartForegroundStyleScale(domain: groups)
                    .chartSymbolScale(domain: groups, range: Array(Self.symbols.prefix(groups.count)))
                    .chartLineStyleScale(domain: groups, range: Self.dashes.prefix(groups.count).map { StrokeStyle(lineWidth: 2, dash: $0) })
                    .chartLegend(chart.series.isEmpty ? .hidden : .visible)
                    .chartXAxisLabel(xTitle)
                    .chartYAxisLabel(yTitle)
                    .chartYAxis { AxisMarks(format: Self.amount) }
                    // Swift Charts puts the lines of an axis of dates where
                    // this calendar starts a day, a month or a year, and
                    // takes their names from the format. Pictures drawn on
                    // macOS 27.3 by processes in the time zones of New York,
                    // Ho Chi Minh City and UTC are the same byte for byte;
                    // with `timeZone` set in place of the calendar they
                    // differ.
                    .environment(\.calendar, ResultChartText.utc)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(ResultChartText.summary(of: chart, request: request, columns: columns, isCutOff: isCutOff))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            ResultChartNotices(chart: chart, isCutOff: isCutOff)
        }
    }

    /// The longest name written whole under an axis of categories.
    private static let nameLength = 24

    /// A long name keeps its two ends, where names of one kind differ.
    private static func short(_ name: String) -> String {
        name.count > nameLength ? "\(name.prefix(nameLength / 2 - 1))…\(name.suffix(nameLength / 2))" : name
    }

    /// An axis of categories keeps the order of `categories` and names as
    /// many of them as stand side by side in the `letters` that fit under
    /// the chart, at most twelve. A name stands under the middle of its
    /// category, so the first and the last one named are those far enough
    /// from the ends of the axis to be written whole. The marks are chosen
    /// among the automatic ones: on macOS 27.3 an axis of text did not keep
    /// to the values given to `AxisMarks`, it marked every category and
    /// drew each name as an ellipsis.
    @ViewBuilder private func plot(letters: Double) -> some View {
        let marked = symbolPlaces
        let marks = Chart(Array(ordered.enumerated()), id: \.offset) { mark($0.element, carriesSymbol: marked.contains($0.offset)) }
        if usesCategories {
            let longest = min(Self.nameLength, chart.categories.map(\.count).max() ?? 1)
            let count = chart.categories.count
            let width = Double(longest + 2)
            let room = max(1, min(12, Int(letters / width)))
            let step = max(1, (count + room - 1) / room)
            let band = letters / Double(max(1, count))
            let half = Double(longest) / 2
            let first = min(max(0, count - 1), max(0, Int((half / band - 0.5).rounded(.up))))
            let named = Set(
                stride(from: first, to: count, by: step)
                    .filter { $0 == first || (Double($0) + 0.5) * band + half <= letters }
                    .map { chart.categories[$0] }
            )
            marks
                .chartXScale(domain: chart.categories)
                .chartXAxis {
                    AxisMarks { value in
                        if let name = value.as(String.self), named.contains(name) {
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel(collisionResolution: .disabled) {
                                Text(Self.short(name))
                            }
                        }
                    }
                }
        } else if chart.scale == .date {
            let positions = chart.points.map(\.position)
            let span = (positions.max() ?? 0) - (positions.min() ?? 0)
            marks.chartXAxis { AxisMarks(format: ResultChartText.axisFormat(span: span)) }
        } else {
            marks
        }
    }

    @ChartContentBuilder
    private func mark(_ point: ResultChart.Point, carriesSymbol: Bool) -> some ChartContent {
        if usesCategories {
            shape(point, x: .value(xTitle, point.label), carriesSymbol: carriesSymbol)
        } else if chart.scale == .date {
            shape(point, x: .value(xTitle, Date(timeIntervalSince1970: point.position)), carriesSymbol: carriesSymbol)
        } else {
            shape(point, x: .value(xTitle, point.position), carriesSymbol: carriesSymbol)
        }
    }

    /// Colour is never the only thing that tells two groups apart: points
    /// differ in their symbol, lines also in their dashes, and each bar
    /// carries the symbol of its group above it.
    @ChartContentBuilder
    private func shape<X: Plottable>(_ point: ResultChart.Point, x: PlottableValue<X>, carriesSymbol: Bool) -> some ChartContent {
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
                .accessibilityLabel(label)
            if carriesSymbol {
                PointMark(x: x, y: y)
                    .foregroundStyle(by: group)
                    .symbol(by: group)
                    .symbolSize(30)
                    .accessibilityHidden(true)
            }
        case .scatter:
            PointMark(x: x, y: y)
                .foregroundStyle(by: group)
                .symbol(by: group)
                .accessibilityLabel(label)
        }
    }
}
