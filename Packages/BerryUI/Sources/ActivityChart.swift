import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// What the sessions of a server did over the last minutes, as three lines,
/// and how the list refreshes.
struct ActivityChart: View {
    let model: ProcessListModel
    /// A low pane keeps the numbers and the buttons and leaves the lines out.
    let isLow: Bool
    @State private var hovered: SessionHistory.Moment?

    private var moments: [SessionHistory.Moment] { model.history.moments }
    /// The moment whose numbers are named: under the pointer, on show, or
    /// the last one.
    private var named: SessionHistory.Moment? { hovered ?? model.past?.moment ?? moments.last }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            ViewThatFits(in: .horizontal) {
                bar(isShort: false)
                bar(isShort: true)
            }
            if !isLow {
                HStack(alignment: .top, spacing: BerryTheme.Space.xs) {
                    // The one number the axis needs.
                    Text(verbatim: "\(ActivityChart.highest(of: moments))")
                        .font(.caption2).monospacedDigit().foregroundStyle(.secondary).accessibilityHidden(true)
                    VStack(spacing: BerryTheme.Space.xs) {
                        plot.frame(height: 40)
                        times
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Numbers and buttons

    private func bar(isShort: Bool) -> some View {
        HStack(spacing: BerryTheme.Space.md) {
            ForEach(kinds, id: \.name) { series in
                let count = "\(named?.counts[keyPath: series.count] ?? 0)"
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1).fill(series.color).frame(width: 10, height: 3)
                    // The rows of the list have the same symbols.
                    if isShort { Image(systemName: series.symbol).foregroundStyle(.secondary) } else {
                        Text(series.name).foregroundStyle(.secondary)
                    }
                    Text(verbatim: count).monospacedDigit()
                }
                .help(series.name)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(series.name)
                .accessibilityValue(count)
            }
            if !isShort, let named, named != moments.last {
                Text(ProcessListText.time(named.readAt)).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            refreshing(isShort: isShort)
        }
        .font(.caption)
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func refreshing(isShort: Bool) -> some View {
        Menu {
            Picker(L("Refresh"), selection: Binding { model.interval } set: { model.refresh(every: $0) }) {
                ForEach(model.intervals, id: \.self) { Text($0.title) }
            }
            .pickerStyle(.inline)
        } label: {
            Text(rhythm(isShort: isShort))
        }
        .controlSize(.small)
        .fixedSize()
        .help(L("How often the list is read again. A server that takes long to answer is asked less often."))
        .accessibilityLabel(L("Refresh"))
        .accessibilityValue(rhythm(isShort: false))
        // Refreshing that stopped has Resume in the notice that says why.
        if model.interval != .off, !model.hasStopped {
            let title = model.isPaused ? L("Go On Refreshing") : L("Pause Refreshing")
            Button {
                model.pauseRefreshing(!model.isPaused)
            } label: {
                Image(systemName: model.isPaused ? "play.fill" : "pause.fill").accessibilityLabel(title)
            }
            .buttonStyle(.borderless)
            .help(title)
        }
    }

    /// How often the list is really read.
    func rhythm(isShort: Bool) -> String {
        if model.interval == .off { return L("Refresh: off") }
        if model.isPaused { return L("Paused") }
        if model.hasStopped { return L("Stopped") }
        if isShort { return L("\(model.slowedTo ?? model.interval.rawValue) s") }
        return model.slowedTo.map { L("Slowed to every \($0) seconds") } ?? model.interval.title
    }

    // MARK: Lines

    struct Series {
        let state: SessionActivityState
        var name: String { ProcessListText.name(of: state) }
        var symbol: String { ProcessListText.look(of: state).symbol }
        let count: KeyPath<SessionHistory.Counts, Int> & Sendable
        let color: Color
    }

    /// Told apart by those who do not see all colours, on both backgrounds:
    /// neighbours are at least 24 apart in the OKLab distance (times 100) for
    /// each kind of colour blindness, and have a contrast of 3 to 1.
    static let series: [Series] = [
        Series(state: .active, count: \.active, color: BerryTheme.dynamic(light: 0x2A78D6, dark: 0x3987E5)),
        Series(state: .waiting, count: \.waiting, color: BerryTheme.dynamic(light: 0xEB6834, dark: 0xD95926)),
        Series(
            state: .idleInTransaction, count: \.idleInTransaction,
            color: BerryTheme.dynamic(light: 0x7A4FD0, dark: 0x9085E9)
        ),
    ]

    private var spoken: String {
        guard let moment = model.past?.moment ?? moments.last else { return "" }
        return ProcessListText.spoken(moment, ofOperations: model.listsOperations)
    }

    /// An operation is there only while it runs, so none is idle.
    private var kinds: [Series] { model.listsOperations ? Array(Self.series.prefix(2)) : Self.series }

    private var plot: some View {
        GeometryReader { geometry in
            let scale = Scale(moments, size: geometry.size)
            Canvas { context, size in draw(in: &context, size: size, scale: scale) }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let place) = phase { hovered = scale.nearest(to: place.x, in: moments) } else { hovered = nil }
                }
                .onTapGesture { place in
                    if let moment = scale.nearest(to: place.x, in: moments) { show(moment) }
                }
        }
        .focusable()
        .onMoveCommand { direction in
            switch direction {
            case .left: step(by: -1)
            case .right: step(by: 1)
            default: break
            }
        }
        .help(L("Click a moment to see its list."))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Sessions over the last minutes"))
        .accessibilityValue(spoken)
        .accessibilityAdjustableAction { step(by: $0 == .increment ? 1 : -1) }
    }

    private var times: some View {
        HStack {
            if let last = moments.last {
                Text(ProcessListText.time(Scale(moments, size: .zero).start))
                Spacer()
                Text(ProcessListText.time(last.readAt))
            }
        }
        .font(.caption2)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }

    private func show(_ moment: SessionHistory.Moment) {
        if moment.id == moments.last?.id { model.showNow() } else { model.show(moment) }
    }

    private func step(by step: Int) {
        guard let last = moments.indices.last else { return }
        let place = model.past.flatMap { past in moments.firstIndex { $0.id >= past.moment.id } } ?? last
        show(moments[min(max(place + step, 0), last)])
    }

    /// The count at the top of the plot.
    nonisolated static func highest(of moments: [SessionHistory.Moment]) -> Int {
        max(moments.map(\.counts.highest).max() ?? 0, 1)
    }

    /// Where a moment and a count are in the plot.
    struct Scale {
        let start: Date
        private let length: TimeInterval
        let highest: Int
        private let size: CGSize
        /// Room for the marks at the edges.
        private static let margin: CGFloat = 4

        init(_ moments: [SessionHistory.Moment], size: CGSize) {
            let last = moments.last?.readAt ?? Date()
            // The last moment is at the right edge. During the first minute
            // the lines grow from there, so that two points do not fill the
            // width.
            length = max(last.timeIntervalSince(moments.first?.readAt ?? last), 60)
            start = last.addingTimeInterval(-length)
            highest = ActivityChart.highest(of: moments)
            self.size = size
        }

        func x(_ moment: SessionHistory.Moment) -> CGFloat {
            Self.margin + moment.readAt.timeIntervalSince(start) / length * max(size.width - 2 * Self.margin, 0)
        }

        func y(_ count: Int) -> CGFloat {
            size.height - Self.margin - CGFloat(count) / CGFloat(highest) * max(size.height - 2 * Self.margin, 0)
        }

        func nearest(to x: CGFloat, in moments: [SessionHistory.Moment]) -> SessionHistory.Moment? {
            moments.min { abs(self.x($0) - x) < abs(self.x($1) - x) }
        }
    }

    /// The moments between two gaps, so that no line is drawn over a time
    /// when nothing was read.
    static func runs(of moments: [SessionHistory.Moment]) -> [ArraySlice<SessionHistory.Moment>] {
        var runs: [ArraySlice<SessionHistory.Moment>] = []
        var start = moments.startIndex
        for index in moments.indices.dropFirst() where moments[index].followsGap {
            runs.append(moments[start..<index])
            start = index
        }
        if start < moments.endIndex { runs.append(moments[start...]) }
        return runs
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, scale: Scale) {
        for count in [0, scale.highest] {
            var line = Path()
            line.move(to: CGPoint(x: 0, y: scale.y(count)))
            line.addLine(to: CGPoint(x: size.width, y: scale.y(count)))
            context.stroke(line, with: .color(BerryTheme.hairline), lineWidth: 1)
        }
        let runs = Self.runs(of: moments)
        for series in kinds {
            for run in runs {
                guard let first = run.first else { continue }
                let points = run.map { CGPoint(x: scale.x($0), y: scale.y($0.counts[keyPath: series.count])) }
                if run.count == 1 {
                    dot(at: CGPoint(x: scale.x(first), y: scale.y(first.counts[keyPath: series.count])), series.color, radius: 2, in: &context)
                    continue
                }
                var path = Path()
                path.addLines(points)
                context.stroke(path, with: .color(series.color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
        for moment in [model.past?.moment, hovered].compactMap({ $0 }) where moments.contains(moment) {
            var line = Path()
            line.move(to: CGPoint(x: scale.x(moment), y: 0))
            line.addLine(to: CGPoint(x: scale.x(moment), y: size.height))
            context.stroke(line, with: .color(.secondary), lineWidth: 1)
            for series in kinds {
                dot(at: CGPoint(x: scale.x(moment), y: scale.y(moment.counts[keyPath: series.count])), series.color, radius: 3, in: &context)
            }
        }
    }

    private func dot(at place: CGPoint, _ color: Color, radius: CGFloat, in context: inout GraphicsContext) {
        let shape = Path(ellipseIn: CGRect(x: place.x - radius, y: place.y - radius, width: 2 * radius, height: 2 * radius))
        context.stroke(shape, with: .color(BerryTheme.panel), lineWidth: 2)
        context.fill(shape, with: .color(color))
    }
}
