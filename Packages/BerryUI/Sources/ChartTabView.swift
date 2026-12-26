import AppKit
import BerryDriverKit
import Charts
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// A chart of the rows of a result: what is asked for, the chart made from it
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
    var message: String? { said.text }
    private let said = PassingMessage()
    private var rows: [[BerryValue]]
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

    /// Makes the first chart. Making the model alone reads no rows.
    func start() {
        if chart == nil, loading == nil { load() }
    }

    func load() {
        loading?.cancel()
        guard hasRows else { return }
        isLoading = true
        said.clear()
        loading = Task { [request, rows] in
            let made = await Self.make(request, rows: rows)
            guard !Task.isCancelled, let made else { return }
            chart = made
            drawn = request
            isLoading = false
        }
    }

    /// Ends the work for a chart that is closed and lets its rows go.
    func close() {
        loading?.cancel()
        rows = []
    }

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
        guard let png = picture() else { return say(L("The picture could not be made."), isFailure: true) }
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        say(L("Picture copied."))
    }

    /// The picture for the Copy command of the Edit menu, which puts it on the
    /// pasteboard itself.
    func pictureToCopy() -> [NSItemProvider] {
        guard let png = picture() else {
            say(L("The picture could not be made."), isFailure: true)
            return []
        }
        say(L("Picture copied."))
        return [NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)]
    }

    /// `chooseFile` shows the save panel and returns nil when it is
    /// cancelled.
    func savePicture(chooseFile: @MainActor () -> URL? = { ExportPanel.chooseFile(named: "chart", fileExtension: "png") }) {
        guard let png = picture() else { return say(L("The picture could not be made."), isFailure: true) }
        guard let url = chooseFile() else { return }
        do {
            try png.write(to: url, options: .atomic)
            say(L("Picture saved."))
        } catch {
            say(error.localizedDescription, isFailure: true)
        }
    }

    private func say(_ text: String, isFailure: Bool = false) { said.say(text, isFailure: isFailure) }
}

/// The chart of a result: a bar with the choices, the chart in all the room
/// that is left, and a line that says which rows it is made from.
struct ChartTabView: View {
    let state: ChartTabState

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = true

    private var model: ResultChartModel { state.model }

    var body: some View {
        let request = Bindable(state.model).request
        VStack(spacing: 0) {
            // Without the labels of the buttons where they would take a line
            // from the chart.
            ViewThatFits(in: .horizontal) {
                if showButtonLabels {
                    HStack(spacing: BerryTheme.Space.sm) {
                        kindPicker(request.kind)
                        choices(request)
                        actions(showsLabels: true)
                        Spacer(minLength: 0)
                    }
                }
                WrappingBar(spacing: BerryTheme.Space.sm, startsAtLeading: true) {
                    kindPicker(request.kind)
                    choices(request)
                    actions(showsLabels: false)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, BerryTheme.Space.md)
            .padding(.vertical, 3)
            .background(.bar)
            Divider()
            if let newer = state.newerResult {
                newerNotice(newer)
                Divider()
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .contextMenu { pictureButtons }
                // With the keyboard on the chart, Copy of the Edit menu takes
                // its picture. A shortcut of the button would take the key
                // from a text that is selected elsewhere in the window.
                .focusable(interactions: .edit)
                .onCopyCommand(perform: copyPicture)
            Divider()
            statusBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: ObjectIdentifier(state.model)) { state.model.start() }
    }

    private var copyPicture: (() -> [NSItemProvider])? {
        guard model.canCopy else { return nil }
        return { state.model.pictureToCopy() }
    }

    // MARK: Choices

    private func kindPicker(_ kind: Binding<ResultChart.Kind>) -> some View {
        Picker(L("Chart type"), selection: kind) {
            ForEach(ResultChart.Kind.allCases) { Text(ResultChartText.name($0)).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    /// A histogram has one column and always counts, so the other choices
    /// are not there.
    @ViewBuilder
    private func choices(_ request: Binding<ResultChart.Request>) -> some View {
        let isHistogram = model.request.kind == .histogram
        if !isHistogram { columnPicker(L("X"), selection: request.x) }
        columnPicker(isHistogram ? L("Value") : L("Y"), selection: request.y)
        if !isHistogram {
            choice(L("Combine")) {
                Picker(L("Combine"), selection: request.combine) {
                    // A bar always stands for all rows of its X value.
                    ForEach(ResultChart.Combine.allCases.filter { $0 != .none || model.request.kind != .bar }) {
                        Text(ResultChartText.name($0)).tag($0)
                    }
                }
            }
        }
        choice(L("Split by")) {
            Picker(L("Split by"), selection: request.split) {
                Text(L("None")).tag(Int?.none)
                ForEach(model.columns.indices, id: \.self) { Text(verbatim: model.columns[$0]).tag(Int?.some($0)) }
            }
        }
    }

    private func columnPicker(_ title: String, selection: Binding<Int>) -> some View {
        choice(title) {
            Picker(title, selection: selection) {
                ForEach(model.columns.indices, id: \.self) { Text(verbatim: model.columns[$0]).tag($0) }
            }
        }
    }

    /// The name of a choice beside its menu, which is cut before it is wider
    /// than the names of most columns.
    private func choice(_ title: String, @ViewBuilder menu: () -> some View) -> some View {
        HStack(spacing: BerryTheme.Space.xs) {
            Text(verbatim: title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            menu()
                .labelsHidden()
                .frame(maxWidth: 170)
        }
        .fixedSize()
    }

    private func actions(showsLabels: Bool) -> some View {
        HStack(spacing: BerryTheme.Space.xs) { pictureButtons }
            .buttonStyle(IconButtonStyle(showsLabel: showsLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabels))
    }

    @ViewBuilder
    private var pictureButtons: some View {
        Button(L("Copy as Picture"), systemImage: "doc.on.doc") { model.copyPicture() }
            .help(L("Copy as Picture"))
            .disabled(!model.canCopy)
        Button(L("Save as PNG…"), systemImage: "square.and.arrow.down") { model.savePicture() }
            .help(L("Save as PNG…"))
            .disabled(!model.canCopy)
    }

    // MARK: Chart

    private func newerNotice(_ newer: EditorResult) -> some View {
        let offer = state.offer(of: newer)
        return TabNotice(ChartText.words(for: offer)) {
            // Without `newer`, whose rows the button would keep alive after
            // the query tab is closed.
            Button(offer == .otherStatement ? L("Show That Result") : L("Show Newer Rows")) { state.takeNewerResult() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !model.hasRows {
            unavailable(L("This result has no rows to draw."))
        } else if let chart = model.chart {
            if chart.points.isEmpty {
                VStack(spacing: BerryTheme.Space.sm) {
                    unavailable(L("No row has a value in the chosen columns. Choose other columns, or Count to count rows."))
                    ResultChartNotices(chart: chart, isCutOff: model.isCutOff)
                }
                .padding(BerryTheme.Space.md)
            } else {
                ResultChartCard(chart: chart, request: model.drawn, columns: model.columns, isCutOff: model.isCutOff)
                    .opacity(model.isLoading ? 0.4 : 1)
                    .overlay { if model.isLoading { ProgressView().controlSize(.small) } }
                    .padding(BerryTheme.Space.md)
            }
        } else {
            LateProgress(text: L("Drawing the chart…"))
        }
    }

    private func unavailable(_ reason: String) -> some View {
        ContentUnavailableView(L("Nothing to draw"), systemImage: "chart.bar", description: Text(verbatim: reason))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Status

    private var statusBar: some View {
        HStack(spacing: BerryTheme.Space.md) {
            WindowEnvironmentBadge()
            if let message = model.message {
                Text(verbatim: message)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: ChartText.origin(of: state.source))
                    .truncationMode(.middle)
                Text(verbatim: ChartText.rows(of: state.source))
                    .monospacedDigit()
                    .layoutPriority(2)
                Text(verbatim: state.source.statement)
                    .fontDesign(.monospaced)
                    .foregroundStyle(.secondary)
                    .layoutPriority(-1)
                    .help(state.source.statement)
            }
            Spacer(minLength: 0)
            if let readAt = state.source.readAt {
                Text(verbatim: ChartText.read(at: readAt))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
            }
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.vertical, 4)
        .background(.bar)
    }
}

/// Which rows a chart is made from, in words.
enum ChartText {
    static func origin(of source: ChartSource) -> String { L("\(source.name) of “\(source.title)”") }

    static func rows(of source: ChartSource) -> String {
        if source.isCutOff { return L("First \(source.rowCount.formatted()) rows") }
        return source.rowCount == 1 ? L("1 row") : L("All \(source.rowCount.formatted()) rows")
    }

    static func read(at date: Date, now: Date = Date()) -> String { L("Rows read at \(ReadTime.text(date, now: now))") }

    static func words(for offer: ChartOffer) -> String {
        switch offer {
        case .changed(let count): L("The rows of this result have changed. It has \(count.formatted()) now.")
        case .runAgain(let count): L("The query was run again and has \(count.formatted()) rows now.")
        case .otherStatement: L("The query tab shows the result of another statement now.")
        }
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

/// A chart with its title and its notices: what the tab shows and what the
/// picture holds, so that neither can say less than the other.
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
