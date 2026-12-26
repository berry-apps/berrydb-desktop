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
        if chart.unjoinedSeries != nil {
            notices.append(L("The \(chart.foldedSeriesCount) smallest groups are drawn as one, Other, without a line, which would join points of different groups"))
        } else if chart.foldedSeriesCount > 0 {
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
        if let range = chart.valueRange {
            sentences.append(L("Values from \(value(range.lowerBound)) to \(value(range.upperBound))"))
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

    /// Which of the categories have their name under the axis, and the most
    /// letters each name has there.
    struct AxisNames: Equatable {
        let places: [Int]
        let length: Int
    }

    /// The names of an axis with room for `letters` in one line. As many
    /// stand side by side as fit, at most twelve, each with up to 24 letters,
    /// or up to 48 where 24 would cost one of them a number: a range of two
    /// moments has about 40. Where that names no more than half of the
    /// categories, every one gets what fits under it instead, if that is six
    /// letters or more, tells them apart and leaves out no number that the
    /// cut meets: a bar without a name cannot be identified. Times, numbers
    /// and classes follow an order from which the missing ones are known, and
    /// without its middle such a name says nothing.
    static func axisNames(of chart: ResultChart, kind: ResultChart.Kind, letters: Double) -> AxisNames {
        let count = chart.categories.count
        let most = chart.categories.allSatisfy { keepsNumbers($0, at: 24) } ? 24 : max(24, min(48, Int(letters) - 2))
        let longest = min(most, chart.categories.map(\.count).max() ?? 1)
        let whole = AxisNames(places: namedPlaces(among: count, letters: letters, length: longest), length: longest)
        guard chart.scale == .category, kind != .histogram, whole.places.count * 2 <= count else { return whole }
        // Half a letter stays free between two names.
        let fitting = Int(letters / Double(max(1, count)) - 0.5)
        guard fitting >= 6, fitting < longest, chart.categories.allSatisfy({ keepsNumbers($0, at: fitting) }) else { return whole }
        let shortened = Set(chart.categories.map { short($0, to: fitting) })
        return shortened.count == count ? AxisNames(places: Array(0 ..< count), length: fitting) : whole
    }

    /// A name stands under the middle of its category, so the first and the
    /// last one named are those far enough from the ends of the axis to be
    /// written whole.
    private static func namedPlaces(among count: Int, letters: Double, length: Int) -> [Int] {
        let band = letters / Double(max(1, count))
        let room = max(1, min(12, Int(letters / Double(length + 2))))
        let step = max(1, (count + room - 1) / room)
        let half = Double(length) / 2
        let first = min(max(0, count - 1), max(0, Int((half / band - 0.5).rounded(.up))))
        return stride(from: first, to: count, by: step).filter { place in
            place == first || (Double(place) + 0.5) * band + half <= letters
        }
    }

    /// A long name keeps its two ends, where names of one kind differ. A
    /// number that the cut meets is left out whole, since a part of it reads
    /// as another number: `1000-1999` would become `100…1999`.
    static func short(_ name: String, to length: Int) -> String {
        guard name.count > length else { return name }
        let letters = Array(name)
        var start = length / 2 - 1
        var end = letters.count - (length - length / 2)
        while end < letters.count, splitsNumber(letters, at: end) { end += 1 }
        // Between two numbers the sign for what is left out reads as "to".
        let isBeforeNumber = letters[end...].first { !$0.isWhitespace }?.isNumber == true
        func endsInNumber() -> Bool { letters[..<start].last { !$0.isWhitespace }?.isNumber == true }
        while start > 0, splitsNumber(letters, at: start) || (isBeforeNumber && endsInNumber()) { start -= 1 }
        return String(letters[..<start]) + "…" + String(letters[end...])
    }

    /// Whether `short` leaves out no more of a name than its length asks for,
    /// which it does to keep from cutting a number.
    private static func keepsNumbers(_ name: String, at length: Int) -> Bool {
        name.count <= length || short(name, to: length).count == length
    }

    /// Whether a cut in front of `place` leaves a part of a number on one
    /// side. To a number belong a mark between two of its digits, as in
    /// `1,000`, `2026-01`, `10:30` and `1 000`, its sign, a currency in front
    /// and a unit that follows at once, as in `10k-20k` and `5%`. A hyphen
    /// after a letter is no sign: `SKU-0001`.
    private static func splitsNumber(_ letters: [Character], at place: Int) -> Bool {
        guard place > 0, place < letters.count else { return false }
        func isDigit(_ index: Int) -> Bool { letters.indices.contains(index) && letters[index].isNumber }
        let before = letters[place - 1]
        let after = letters[place]
        let signs = "-−–+"
        let isAfterSign = signs.contains(before)
        if before.isNumber {
            return after.isNumber || after.isLetter || "%‰".contains(after) || isDigit(place + 1)
        }
        if signs.contains(after), isDigit(place - 2), isDigit(place + 1) { return true }
        if after.isCurrencySymbol { return isAfterSign && isDigit(place + 1) }
        guard after.isNumber else { return false }
        if isDigit(place - 2) || ".,".contains(before) || before.isCurrencySymbol { return true }
        guard isAfterSign else { return false }
        return place < 2 || !letters[place - 2].isLetter || isDigit(place - 3)
    }

    /// How the axis names a moment, by the seconds between the first point
    /// and the last. The X values are read as UTC, so the names are in UTC
    /// too: in the time zone of the Mac, a day of the result would stand
    /// under the name of the day before or of the same day, depending on
    /// where the Mac is. A month carries its year, since the picture is
    /// read without the query.
    static func axisFormat(span: Double, locale: Locale = .autoupdatingCurrent) -> Date.FormatStyle {
        let style = Date.FormatStyle(locale: locale, calendar: utc, timeZone: .gmt)
        let day = 86_400.0
        return if span <= 2 * day {
            style.day().month(.abbreviated).hour().minute()
        } else if span <= 183 * day {
            style.day().month(.abbreviated)
        } else if span <= 1100 * day {
            style.month(.abbreviated).year()
        } else {
            style.year()
        }
    }

    /// The calendar of the axis of dates, which puts its lines at the start
    /// of a day, a month or a year.
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private static func name(of column: Int, in columns: [String]) -> String {
        column < columns.count ? columns[column] : ""
    }
}
