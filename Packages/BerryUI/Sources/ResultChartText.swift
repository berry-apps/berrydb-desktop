import Foundation

/// The words of Visualize Result: the names in its menus, the title of a
/// chart, and what is said under it and to VoiceOver.
enum ResultChartText {
    static func name(_ kind: ResultChart.Kind) -> String {
        switch kind {
        case .bar: L("Bar")
        case .line: L("Line")
        case .scatter: L("Scatter")
        case .histogram: L("Histogram")
        }
    }

    static func name(_ combine: ResultChart.Combine) -> String {
        switch combine {
        case .none: L("Every row")
        case .sum: L("Sum")
        case .average: L("Average")
        case .minimum: L("Minimum")
        case .maximum: L("Maximum")
        case .count: L("Count")
        }
    }

    /// What the Y axis shows.
    static func measure(_ request: ResultChart.Request, columns: [String]) -> String {
        let y = name(of: request.y, in: columns)
        if request.kind == .histogram { return L("Rows") }
        return switch request.combine {
        case .none: y
        case .sum: L("Sum of \(y)")
        case .average: L("Average of \(y)")
        case .minimum: L("Minimum of \(y)")
        case .maximum: L("Maximum of \(y)")
        case .count: L("Count of \(y)")
        }
    }

    /// The line above the chart, which is also in its picture.
    static func title(_ request: ResultChart.Request, columns: [String]) -> String {
        let subject = request.kind == .histogram
            ? L("Histogram of \(name(of: request.y, in: columns))")
            : L("\(measure(request, columns: columns)) by \(name(of: request.x, in: columns))")
        guard let split = request.split else { return subject }
        return L("\(subject), split by \(name(of: split, in: columns))")
    }

    /// What a reader has to know before trusting the chart. Shown under it,
    /// and so in its picture too.
    static func notices(for chart: ResultChart, isCutOff: Bool) -> [String] {
        var notices: [String] = []
        if isCutOff { notices.append(L("Based on the first \(chart.rowCount) rows")) }
        if chart.rowsLeftOut == 1 {
            notices.append(L("1 row without a value left out"))
        } else if chart.rowsLeftOut > 1 {
            notices.append(L("\(chart.rowsLeftOut) rows without a value left out"))
        }
        if chart.points.count < chart.pointCount {
            notices.append(L("\(chart.points.count) of \(chart.pointCount) points drawn, evenly spaced"))
        }
        if chart.foldedSeriesCount > 0 {
            notices.append(L("The \(chart.foldedSeriesCount) smallest groups are drawn as one, Other"))
        }
        return notices
    }

    /// The chart in a few sentences, for VoiceOver.
    static func summary(of chart: ResultChart, request: ResultChart.Request, columns: [String], isCutOff: Bool) -> String {
        let kind = switch request.kind {
        case .bar: L("Bar chart")
        case .line: L("Line chart")
        case .scatter: L("Scatter chart")
        case .histogram: L("Histogram")
        }
        var sentences = [kind, title(request, columns: columns), L("\(chart.points.count) points")]
        if let lowest = chart.points.map(\.y).min(), let highest = chart.points.map(\.y).max() {
            sentences.append(L("Values from \(value(lowest)) to \(value(highest))"))
        }
        if !chart.series.isEmpty {
            sentences.append(L("Groups: \(chart.series.joined(separator: ", "))"))
        }
        return (sentences + notices(for: chart, isCutOff: isCutOff)).joined(separator: ". ") + "."
    }

    /// One point, for VoiceOver: its group, where it is on the X axis, and
    /// its value.
    static func label(of point: ResultChart.Point, in chart: ResultChart) -> String {
        let place = chart.series.isEmpty ? point.label : "\(chart.series[point.series]), \(point.label)"
        return "\(place): \(value(point.y))"
    }

    static func value(_ number: Double) -> String { number.formatted() }

    private static func name(of column: Int, in columns: [String]) -> String {
        column < columns.count ? columns[column] : ""
    }
}
