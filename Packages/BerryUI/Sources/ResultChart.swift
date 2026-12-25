import BerryDriverKit
import Foundation

/// What Visualize Result draws: the loaded rows of a result reduced to
/// points. `make` reads every row once or twice and holds a few numbers for
/// each, so it runs off the main actor, and what it returns is small: a view
/// with a mark for each of 100,000 rows would not move any more, so at most
/// `pointLimit` points are drawn and the chart says when that leaves some
/// out.
struct ResultChart: Equatable, Sendable {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case bar, line, scatter, histogram

        var id: String { rawValue }
    }

    /// How rows with the same X value and the same group become one point.
    /// The names and the results are those of the SQL aggregate functions:
    /// rows without a value take no part, not even in the count.
    enum Combine: String, CaseIterable, Identifiable, Sendable {
        case none, sum, average, minimum, maximum, count

        var id: String { rawValue }
    }

    /// Columns by their place in the result. A histogram counts the values
    /// of `y` and uses neither `x` nor `combine`.
    struct Request: Equatable, Sendable {
        var kind = Kind.bar
        var x: Int
        var y: Int
        var split: Int?
        var combine = Combine.none
    }

    enum Scale: Equatable, Sendable {
        case category, number, date
    }

    struct Point: Equatable, Sendable {
        /// The X value as the result shows it.
        let label: String
        /// The X value on an axis of numbers, its seconds since 1970 on one
        /// of dates, and its place among `categories` otherwise.
        let position: Double
        let y: Double
        /// An index into `series`; 0 when the chart is not split.
        let series: Int
    }

    /// Marks drawn at most. Swift Charts lays out each one and gives each
    /// an accessibility element, so the time to draw grows with their
    /// number, and a plot a few hundred points wide shows no more of them.
    static let pointLimit = 2000
    /// Groups a legend can still tell apart by symbol and line pattern.
    static let seriesLimit = 12

    let scale: Scale
    /// The groups of "Split by" in the order they first appear, and after
    /// them the one that holds the smallest groups together when there are
    /// more than `seriesLimit`. Empty when the chart is not split.
    let series: [String]
    /// In the order of the X axis.
    let points: [Point]
    /// The labels of an axis of categories, in its order.
    let categories: [String]
    /// The points before any were left out to stay within `pointLimit`.
    let pointCount: Int
    /// The rows that were read.
    let rowCount: Int
    /// The rows among them without a value to draw.
    let rowsLeftOut: Int
    /// The groups drawn together as the last one of `series`.
    let foldedSeriesCount: Int

    /// Nil when the task that asked was cancelled.
    static func make(_ request: Request, rows: [[BerryValue]]) -> ResultChart? {
        var builder = Builder(request: request, rows: rows)
        return request.kind == .histogram ? builder.histogram() : builder.chart()
    }

    // MARK: Dates

    /// A point in time as seconds since 1970, for a day, a timestamp and
    /// text in the ISO 8601 forms databases return.
    static func instant(of value: BerryValue) -> Double? {
        switch value {
        case .timestamp(let date, _):
            return date.timeIntervalSince1970
        case .date(let day):
            guard let year = day.year, let month = day.month, let date = day.day else { return nil }
            return BerryValue.daysSince1970(year: year, month: month, day: date).map { Double($0) * 86_400 }
        case .text(let text):
            return instant(ofISO: text)
        default:
            return nil
        }
    }

    /// `2024-03`, `2024-03-01`, and a day followed by `T` or a space and a
    /// time to the minute, the second or a fraction of it, with `Z` or an
    /// offset such as `+07`, `+0700` or `+07:00`. A time without either is
    /// taken as UTC: what matters is the order of the values of one column.
    static func instant(ofISO text: String) -> Double? {
        let bytes = Array(text.utf8)
        guard (7 ... 40).contains(bytes.count) else { return nil }
        var index = 0
        func skip(_ candidates: String) -> UInt8? {
            guard index < bytes.count, candidates.utf8.contains(bytes[index]) else { return nil }
            index += 1
            return bytes[index - 1]
        }
        func number(digits: Int) -> Int? {
            guard index + digits <= bytes.count else { return nil }
            var value = 0
            for byte in bytes[index ..< index + digits] {
                guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
                value = value * 10 + Int(byte - UInt8(ascii: "0"))
            }
            index += digits
            return value
        }

        guard let year = number(digits: 4), skip("-") != nil, let month = number(digits: 2) else { return nil }
        var day = 1
        let hasDay = skip("-") != nil
        if hasDay {
            guard let value = number(digits: 2) else { return nil }
            day = value
        }
        guard let days = BerryValue.daysSince1970(year: year, month: month, day: day) else { return nil }
        var seconds = Double(days) * 86_400
        if index == bytes.count { return seconds }

        guard hasDay, skip("T ") != nil, let hour = number(digits: 2), hour < 24, skip(":") != nil,
              let minute = number(digits: 2), minute < 60
        else { return nil }
        seconds += Double(hour * 3600 + minute * 60)
        if skip(":") != nil {
            guard let second = number(digits: 2), second <= 60 else { return nil }
            seconds += Double(second)
            if skip(".,") != nil {
                var scale = 0.1
                let start = index
                while let digit = number(digits: 1) {
                    seconds += Double(digit) * scale
                    scale /= 10
                }
                guard index > start else { return nil }
            }
        }
        if index == bytes.count || (skip("Zz") != nil && index == bytes.count) { return seconds }

        guard let sign = skip("+-"), let offsetHours = number(digits: 2), offsetHours < 24 else { return nil }
        var offset = offsetHours * 3600
        if index < bytes.count {
            _ = skip(":")
            guard let offsetMinutes = number(digits: 2), offsetMinutes < 60 else { return nil }
            offset += offsetMinutes * 60
        }
        guard index == bytes.count else { return nil }
        return seconds - Double(sign == UInt8(ascii: "+") ? offset : -offset)
    }
}

// MARK: - Building

private struct Builder {
    /// One row with a value to draw.
    private struct Sample {
        let row: Int
        let position: Double
        let y: Double
        var series: Int
    }

    private struct Place: Hashable {
        let position: Double
        let series: Int
    }

    private struct Total {
        let row: Int
        var sum: Double
        var count = 1
        var minimum: Double
        var maximum: Double
    }

    let request: ResultChart.Request
    let rows: [[BerryValue]]
    private var seriesNames: [String] = []
    private var seriesRows: [Int] = []
    private var seriesIndex: [String: Int] = [:]
    private var foldedSeriesCount = 0
    private var leftOut = 0

    init(request: ResultChart.Request, rows: [[BerryValue]]) {
        self.request = request
        self.rows = rows
    }

    private func value(_ column: Int, of row: [BerryValue]) -> BerryValue? {
        column < row.count && !row[column].isNull ? row[column] : nil
    }

    private func number(_ value: BerryValue?) -> Double? {
        guard let number = value?.numericValue, number.isFinite else { return nil }
        return number
    }

    /// The group of a row; every row is in group 0 when nothing splits them.
    private mutating func series(of row: [BerryValue]) -> Int {
        guard let split = request.split else { return 0 }
        let name = (split < row.count ? row[split].displayString : nil) ?? "NULL"
        if let index = seriesIndex[name] {
            seriesRows[index] += 1
            return index
        }
        seriesIndex[name] = seriesNames.count
        seriesNames.append(name)
        seriesRows.append(1)
        return seriesNames.count - 1
    }

    /// Keeps the groups with the most rows and gives the others one group
    /// at the end, so that their rows are still in the chart.
    private mutating func foldSeries(_ samples: inout [Sample]) {
        guard seriesNames.count > ResultChart.seriesLimit else { return }
        let kept = seriesNames.indices
            .sorted { (seriesRows[$0], -$0) > (seriesRows[$1], -$1) }
            .prefix(ResultChart.seriesLimit - 1)
            .sorted()
        var moved = Array(repeating: kept.count, count: seriesNames.count)
        for (place, index) in kept.enumerated() { moved[index] = place }
        foldedSeriesCount = seriesNames.count - kept.count
        seriesNames = kept.map { seriesNames[$0] } + [L("Other")]
        for index in samples.indices { samples[index].series = moved[samples[index].series] }
    }

    private func scale() -> ResultChart.Scale {
        var (hasValue, allNumbers, allDates) = (false, true, true)
        for row in rows {
            guard let x = value(request.x, of: row) else { continue }
            hasValue = true
            if allNumbers, number(x) == nil { allNumbers = false }
            if allDates, ResultChart.instant(of: x) == nil { allDates = false }
            if !allNumbers, !allDates { return .category }
        }
        guard hasValue else { return .category }
        return allNumbers ? .number : .date
    }

    mutating func chart() -> ResultChart? {
        let scale = scale()
        var samples: [Sample] = []
        var categories: [String] = []
        var categoryIndex: [String: Int] = [:]
        for (index, row) in rows.enumerated() {
            if index.isMultiple(of: 8192), Task.isCancelled { return nil }
            guard let x = value(request.x, of: row), let yValue = value(request.y, of: row),
                  let y = request.combine == .count ? 1 : number(yValue)
            else {
                leftOut += 1
                continue
            }
            let position: Double
            switch scale {
            case .number: position = number(x) ?? 0
            case .date: position = ResultChart.instant(of: x) ?? 0
            case .category:
                let label = x.displayString ?? ""
                if let known = categoryIndex[label] {
                    position = Double(known)
                } else {
                    categoryIndex[label] = categories.count
                    position = Double(categories.count)
                    categories.append(label)
                }
            }
            samples.append(Sample(row: index, position: position, y: y, series: series(of: row)))
        }
        foldSeries(&samples)

        if request.combine != .none {
            var places: [Place: Int] = [:]
            var totals: [(place: Place, total: Total)] = []
            for sample in samples {
                let place = Place(position: sample.position, series: sample.series)
                if let index = places[place] {
                    totals[index].total.sum += sample.y
                    totals[index].total.count += 1
                    totals[index].total.minimum = min(totals[index].total.minimum, sample.y)
                    totals[index].total.maximum = max(totals[index].total.maximum, sample.y)
                } else {
                    places[place] = totals.count
                    totals.append((place, Total(row: sample.row, sum: sample.y, minimum: sample.y, maximum: sample.y)))
                }
            }
            samples = totals.map { place, total in
                let y: Double = switch request.combine {
                case .none, .sum: total.sum
                case .average: total.sum / Double(total.count)
                case .minimum: total.minimum
                case .maximum: total.maximum
                case .count: Double(total.count)
                }
                return Sample(row: total.row, position: place.position, y: y, series: place.series)
            }
        }
        if Task.isCancelled { return nil }
        // Rows of one X value stay in the order of the result.
        samples.sort { ($0.position, $0.row) < ($1.position, $1.row) }

        let drawn = Self.thinned(samples)
        let points = drawn.map { sample in
            ResultChart.Point(
                label: rows[sample.row][request.x].displayString ?? "", position: sample.position, y: sample.y, series: sample.series
            )
        }
        var seen = Set<String>()
        return ResultChart(
            scale: scale, series: request.split == nil ? [] : seriesNames, points: points,
            categories: points.map(\.label).filter { seen.insert($0).inserted }, pointCount: samples.count, rowCount: rows.count,
            rowsLeftOut: leftOut, foldedSeriesCount: foldedSeriesCount
        )
    }

    /// Every n-th sample, first and last included, when there are more than
    /// can be drawn.
    private static func thinned(_ samples: [Sample]) -> [Sample] {
        let limit = ResultChart.pointLimit
        guard samples.count > limit else { return samples }
        return (0 ..< limit).map { samples[$0 * (samples.count - 1) / (limit - 1)] }
    }

    /// The values of the Y column counted in classes of equal width. Their
    /// number follows Sturges' rule, one more than the binary logarithm of
    /// the number of values, which suits the few hundred to few thousand
    /// rows a result holds.
    mutating func histogram() -> ResultChart? {
        var samples: [Sample] = []
        for (index, row) in rows.enumerated() {
            if index.isMultiple(of: 8192), Task.isCancelled { return nil }
            guard let y = number(value(request.y, of: row)) else {
                leftOut += 1
                continue
            }
            samples.append(Sample(row: index, position: 0, y: y, series: series(of: row)))
        }
        foldSeries(&samples)
        guard let lowest = samples.map(\.y).min(), let highest = samples.map(\.y).max() else {
            return ResultChart(
                scale: .category, series: [], points: [], categories: [], pointCount: 0, rowCount: rows.count, rowsLeftOut: leftOut,
                foldedSeriesCount: 0
            )
        }
        let classCount = lowest == highest ? 1 : min(50, Int(log2(Double(samples.count)).rounded(.up)) + 1)
        let width = (highest - lowest) / Double(classCount)
        let seriesCount = max(1, seriesNames.count)
        var counts = Array(repeating: Array(repeating: 0, count: seriesCount), count: classCount)
        for sample in samples {
            let place = width > 0 ? min(classCount - 1, Int((sample.y - lowest) / width)) : 0
            counts[place][sample.series] += 1
        }
        let edges = (0 ... classCount).map { lowest + width * Double($0) }
        var texts = edges.map { $0.formatted(.number.precision(.significantDigits(1 ... 4))) }
        if Set(texts).count < texts.count { texts = edges.map { String($0) } }
        let categories = (0 ..< classCount).map { "\(texts[$0]) – \(texts[$0 + 1])" }
        var points: [ResultChart.Point] = []
        for place in 0 ..< classCount {
            // An empty class keeps its place on the axis; a group that has
            // nothing in it needs no bar there.
            for series in 0 ..< seriesCount where counts[place][series] > 0 || request.split == nil {
                points.append(.init(label: categories[place], position: Double(place), y: Double(counts[place][series]), series: series))
            }
        }
        return ResultChart(
            scale: .category, series: request.split == nil ? [] : seriesNames, points: points, categories: categories,
            pointCount: points.count, rowCount: rows.count, rowsLeftOut: leftOut, foldedSeriesCount: foldedSeriesCount
        )
    }
}
