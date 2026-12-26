import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryUI

@Suite("The data of a result chart")
struct ResultChartTests {
    private typealias Request = ResultChart.Request

    private func chart(_ request: ResultChart.Request, _ rows: [[BerryValue]]) throws -> ResultChart {
        try #require(ResultChart.make(request, rows: rows))
    }

    private func rows(_ sql: String, on connection: any DriverConnection) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    // MARK: Combining rows

    /// Each way of combining gives what the database gives for the same
    /// rows. A customer whose rows all lack an amount has no point, where
    /// SQL returns a row with NULL or 0 for it.
    @Test(arguments: [
        (ResultChart.Combine.sum, "SUM"), (.average, "AVG"), (.minimum, "MIN"), (.maximum, "MAX"), (.count, "COUNT"),
    ])
    func combiningMatchesTheSameCalculationInSQL(combine: ResultChart.Combine, function: String) async throws {
        let path = NSTemporaryDirectory() + "berry-chart-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try await SQLiteDriver().connect(.sqlite(path: path))
        for sql in [
            "CREATE TABLE sales (customer TEXT, status TEXT, amount NUMERIC)",
            """
            INSERT INTO sales VALUES ('an', 'paid', 10), ('binh', 'paid', 2.5), ('an', 'open', 4), ('an', 'paid', 7.25),
            ('chi', 'open', NULL), ('binh', 'open', -3), ('binh', 'paid', NULL), ('dung', 'paid', 100), ('an', 'paid', 0.5),
            ('dung', 'open', 1), (NULL, 'paid', 9)
            """,
        ] {
            _ = try await rows(sql, on: connection)
        }
        let loaded = try await rows("SELECT customer, status, amount FROM sales", on: connection)

        let whole = try chart(Request(x: 0, y: 2, combine: combine), loaded)
        let expected = try await rows(
            "SELECT customer, \(function)(amount) FROM sales WHERE customer IS NOT NULL GROUP BY customer HAVING COUNT(amount) > 0",
            on: connection
        )
        #expect(Dictionary(uniqueKeysWithValues: whole.points.map { ($0.label, $0.y) })
            == Dictionary(uniqueKeysWithValues: expected.map { ($0[0].displayString ?? "", $0[1].numericValue ?? .nan) }))
        #expect(whole.points.count == 3)
        #expect(whole.rowsLeftOut == 3)

        let split = try chart(Request(x: 0, y: 2, split: 1, combine: combine), loaded)
        let expectedSplit = try await rows(
            """
            SELECT customer || '/' || status, \(function)(amount) FROM sales WHERE customer IS NOT NULL
            GROUP BY customer, status HAVING COUNT(amount) > 0
            """,
            on: connection
        )
        #expect(Dictionary(uniqueKeysWithValues: split.points.map { ("\($0.label)/\(split.series[$0.series])", $0.y) })
            == Dictionary(uniqueKeysWithValues: expectedSplit.map { ($0[0].displayString ?? "", $0[1].numericValue ?? .nan) }))
        #expect(split.series == ["paid", "open"])
    }

    @Test func everyRowIsAPointWhenNothingIsCombined() throws {
        let made = try chart(Request(kind: .scatter, x: 0, y: 1), [
            [.text("US"), .int(120)], [.text("VN"), .double(45.5)], [.text("US"), .decimal("30.25")],
        ])

        #expect(made.points == [
            .init(label: "US", position: 0, y: 120, series: 0), .init(label: "US", position: 0, y: 30.25, series: 0),
            .init(label: "VN", position: 1, y: 45.5, series: 0),
        ])
        #expect(made.categories == ["US", "VN"])
        #expect(made.series.isEmpty)
        #expect(made.scale == .category)
    }

    /// Bars of one X value are drawn one on another, so a bar is the sum
    /// of its rows whether that was asked for or not, and none of the rows
    /// may be left out to stay within the number of marks.
    @Test(.timeLimit(.minutes(1)))
    func aBarStandsForAllItsRowsHoweverManyThereAre() throws {
        let rows: [[BerryValue]] = (0 ..< 100_000).map { [.text("status \($0 % 5)"), .int(10)] }

        let made = try chart(Request(x: 0, y: 1), rows)
        #expect(made.points.map(\.label) == (0 ..< 5).map { "status \($0)" })
        #expect(made.points.map(\.y) == Array(repeating: 200_000, count: 5))
        #expect(ResultChartText.notices(for: made, isCutOff: false).isEmpty)
    }

    /// More bars than can be drawn: whole X values go, with all their
    /// groups, and each bar that is drawn has its full height.
    @Test(.timeLimit(.minutes(1)))
    func barsThatAreLeftOutGoWithAllTheirGroups() throws {
        let rows: [[BerryValue]] = (0 ..< 30_000).map { [.int(Int64($0 / 6)), .int(1), .text("g\($0 % 3)")] }

        let made = try chart(Request(x: 0, y: 1, split: 2, combine: .sum), rows)
        #expect(made.pointCount == 15_000)
        #expect(made.points.count <= ResultChart.pointLimit)
        #expect(made.points.count > ResultChart.pointLimit / 2)
        #expect(made.points.allSatisfy { $0.y == 2 })
        let groupsOfBar = Dictionary(grouping: made.points, by: \.position).mapValues { $0.map(\.series).sorted() }
        #expect(groupsOfBar.values.allSatisfy { $0 == [0, 1, 2] })
        #expect(groupsOfBar[0] != nil && groupsOfBar[4999] != nil)
    }

    // MARK: Rows without a value

    @Test func rowsWithoutAValueAreLeftOutAndCounted() throws {
        let rows: [[BerryValue]] = [
            [.text("US"), .int(120)], [.text("VN"), .text("not a number")], [.text("FR"), .null], [.null, .int(5)], [.text("DE")],
            [.text("JP"), .double(.nan)],
        ]

        let made = try chart(Request(x: 0, y: 1), rows)
        #expect(made.points.map(\.label) == ["US"])
        #expect(made.rowsLeftOut == 5)
        #expect(made.rowCount == 6)
        #expect(ResultChartText.notices(for: made, isCutOff: false) == ["5 rows without a value left out"])

        // A count takes any value, as COUNT(column) does.
        let counted = try chart(Request(x: 0, y: 1, combine: .count), rows)
        #expect(counted.points.map(\.label) == ["US", "VN", "JP"])
        #expect(counted.rowsLeftOut == 3)
    }

    @Test func aResultCutOffByTheRowLimitSaysSo() throws {
        let made = try chart(Request(x: 0, y: 1), (1 ... 300).map { [.int(Int64($0)), .int(Int64($0))] } + [[.int(7), .null]])

        #expect(ResultChartText.notices(for: made, isCutOff: true) == [
            "Based on the first 301 rows", "1 row without a value left out",
        ])
        #expect(ResultChartText.notices(for: made, isCutOff: false) == ["1 row without a value left out"])
        let summary = ResultChartText.summary(of: made, request: Request(x: 0, y: 1), columns: ["id", "total"], isCutOff: true)
        #expect(summary == "Bar chart. total by id. 300 points. Values from 1 to 300. Based on the first 301 rows. 1 row without a value left out.")
    }

    // MARK: The X axis

    /// The texts are in an order that neither the result nor an
    /// alphabetical sort has: the last one names an earlier time than the
    /// two before it, through its offset.
    @Test func datesSortByTimeAlsoAsISOText() throws {
        let made = try chart(Request(kind: .line, x: 0, y: 1), [
            [.text("2024-03-01 08:30:00"), .int(4)], [.text("2024-03"), .int(2)], [.text("2023-12-31T23:59:59.5Z"), .int(1)],
            [.text("2024-03-01T09:00:00+07:00"), .int(3)], [.text("2024-03-01T08:30:00.25-0100"), .int(5)],
        ])

        #expect(made.scale == .date)
        #expect(made.points.map(\.y) == [1, 2, 3, 4, 5])
        #expect(made.points.map(\.position) == [1_704_067_199.5, 1_709_251_200, 1_709_258_400, 1_709_281_800, 1_709_285_400.25])
        #expect(made.categories.first == "2023-12-31T23:59:59.5Z")
    }

    @Test func daysAndTimestampsSortByTime() throws {
        let later = Date(timeIntervalSince1970: 1_709_300_000)
        let made = try chart(Request(x: 0, y: 1), [
            [.timestamp(later, hasTimezone: true), .int(2)], [.date(DateComponents(year: 2024, month: 3, day: 1)), .int(1)],
        ])

        #expect(made.scale == .date)
        #expect(made.points.map(\.y) == [1, 2])
    }

    /// The X values are read as UTC, so the axis names them in UTC. In the
    /// time zone of the Mac, the first moment would stand under the day
    /// before on a Mac west of Greenwich and the second under the day after
    /// on one east of it. Where the lines of the axis stand is up to Swift
    /// Charts and shows in a picture only.
    @Test func theAxisNamesMomentsInUTC() throws {
        let made = try chart(Request(kind: .line, x: 0, y: 1), [
            [.date(DateComponents(year: 2024, month: 2, day: 4)), .int(1)], [.text("2024-02-04T23:30:00Z"), .int(2)],
        ])
        let english = Locale(identifier: "en_US")
        let day = 86_400.0
        for point in made.points {
            let moment = Date(timeIntervalSince1970: point.position)
            #expect(moment.formatted(ResultChartText.axisFormat(span: 27 * day, locale: english)) == "Feb 4")
            #expect(moment.formatted(ResultChartText.axisFormat(span: day, locale: english)).hasPrefix("Feb 4"))
            #expect(moment.formatted(ResultChartText.axisFormat(span: 400 * day, locale: english)) == "Feb 2024")
            #expect(moment.formatted(ResultChartText.axisFormat(span: 4000 * day, locale: english)) == "2024")
        }
        #expect(made.points.count == 2)
        #expect(ResultChartText.utc.timeZone == .gmt)
    }

    /// Keys of 64 bits and long decimals differ beyond what a `Double`
    /// holds. Read as numbers, neighbours would be one X value with one sum.
    @Test func numbersADoubleCannotHoldStayApartOnTheXAxis() throws {
        let keys = try chart(Request(x: 0, y: 1, combine: .sum), (0 ..< 4).map { [.int(1_234_567_890_123_456_789 + Int64($0)), .int(1)] })
        #expect(keys.scale == .category)
        #expect(keys.points.map(\.label) == (0 ..< 4).map { String(1_234_567_890_123_456_789 + $0) })
        #expect(keys.points.map(\.y) == [1, 1, 1, 1])

        let decimals = try chart(
            Request(kind: .line, x: 0, y: 1, combine: .sum), (0 ..< 3).map { [.decimal("0.1234567890123456789\($0)"), .int(1)] }
        )
        #expect(decimals.scale == .category)
        #expect(decimals.points.count == 3)

        let neighbours = try chart(Request(x: 0, y: 1, combine: .sum), [[.int(1 << 53), .int(1)], [.int((1 << 53) + 1), .int(1)]])
        #expect(neighbours.scale == .category)
        #expect(neighbours.points.map(\.y) == [1, 1])

        // An average as PostgreSQL returns it, and the same long number twice.
        let apart = try chart(Request(kind: .line, x: 0, y: 1), [
            [.int(1 << 53), .int(1)], [.decimal("3.5000000000000000"), .int(1)], [.decimal("4.2500000000000000"), .int(1)],
            [.int(1_234_567_890_123_456_789), .int(1)], [.int(1_234_567_890_123_456_789), .int(1)],
        ])
        #expect(apart.scale == .number)
    }

    /// Under a bar a time is a name. PostgreSQL returns the months of
    /// `date_trunc` as timestamps, far too long to stand side by side.
    @Test func aTimeUnderABarIsWrittenAsItsDay() throws {
        func moment(_ day: Int, _ seconds: Double = 0) -> BerryValue {
            .timestamp(Date(timeIntervalSince1970: 1_704_067_200 + Double(day) * 86_400 + seconds), hasTimezone: true)
        }
        let months = try chart(Request(x: 0, y: 1), [[moment(31), .int(2)], [moment(0), .int(1)], [moment(60), .int(3)]])
        #expect(months.categories == ["2024-01-01", "2024-02-01", "2024-03-01"])
        #expect(months.points.map(\.y) == [1, 2, 3])

        let hours = try chart(Request(x: 0, y: 1), [[moment(0, 5_400), .int(1)], [moment(1), .int(2)]])
        #expect(hours.categories == ["2024-01-01 01:30:00", "2024-01-02 00:00:00"])

        // What the result already shows as a month or a day stays as it is.
        let texts = try chart(Request(x: 0, y: 1), [[.text("2024-02"), .int(1)], [.text("2024-01"), .int(2)]])
        #expect(texts.categories == ["2024-01", "2024-02"])
    }

    @Test(arguments: ["2024-13-01", "2024-02-30", "2024", "20240301", "2024-03-01T25:00", "2024-03-01 10:00:00 pm", "March 2024", "2024-03-01T10:00+"])
    func textThatIsNoDateKeepsTheOrderOfTheResult(text: String) throws {
        #expect(ResultChart.instant(ofISO: text) == nil)
        let made = try chart(Request(x: 0, y: 1), [[.text("2024-03-01"), .int(1)], [.text(text), .int(2)], [.text("2023-01-01"), .int(3)]])

        #expect(made.scale == .category)
        #expect(made.points.map(\.y) == [1, 2, 3])
    }

    @Test func numbersOnTheXAxisSortByValue() throws {
        let made = try chart(Request(kind: .scatter, x: 0, y: 1), [
            [.int(10), .int(1)], [.decimal("2.5"), .int(2)], [.double(-1), .int(3)],
        ])

        #expect(made.scale == .number)
        #expect(made.points.map(\.position) == [-1, 2.5, 10])
        #expect(made.categories == ["-1.0", "2.5", "10"])
    }

    // MARK: Groups

    @Test func theSmallestGroupsAreDrawnAsOne() throws {
        var rows: [[BerryValue]] = []
        for group in 0 ..< 20 {
            // Group 0 has one row, group 19 has twenty.
            rows += Array(repeating: [.text("x"), .int(1), .text("g\(group)")], count: group + 1)
        }

        let made = try chart(Request(x: 0, y: 1, split: 2, combine: .sum), rows)

        #expect(made.series == (9 ... 19).map { "g\($0)" } + ["Other"])
        #expect(made.foldedSeriesCount == 9)
        // The group of the rest starts with the first row of the result.
        #expect(made.points.first == .init(label: "x", position: 0, y: 45, series: 11))
        #expect(made.points.map(\.y).reduce(0, +) == 210)
        #expect(ResultChartText.notices(for: made, isCutOff: false) == ["The 9 smallest groups are drawn as one, Other"])
        #expect(ResultChartText.label(of: made.points[1], in: made) == "g9, x: 10")
    }

    /// Fourteen groups with a row for each of six X values.
    @MainActor @Test func noLineJoinsPointsOfDifferentGroups() throws {
        var rows: [[BerryValue]] = []
        for group in 0 ..< 14 {
            for x in 0 ..< 6 { rows.append([.int(Int64(x)), .double(Double(group * 3 + x)), .text("g\(group)")]) }
        }

        let everyRow = try chart(Request(kind: .line, x: 0, y: 1, split: 2), rows)
        #expect(everyRow.series.last == "Other")
        #expect(everyRow.unjoinedSeries == 11)
        // The legend draws the line of a group too.
        let widths: [CGFloat] = ResultChartCard.lineStyles(of: everyRow).map { $0.lineWidth }
        #expect(widths == Array(repeating: 2, count: 11) + [0])
        // The rows of the three groups are all there, each as it is.
        let others: [Double] = everyRow.points.filter { $0.series == 11 }.map(\.y)
        let expected: [Double] = [33, 34, 35, 36, 37, 38, 36, 37, 38, 39, 40, 41, 39, 40, 41, 42, 43, 44]
        #expect(others.sorted() == expected.sorted())
        #expect(ResultChartText.notices(for: everyRow, isCutOff: false) == [
            "The 3 smallest groups are drawn as one, Other, without a line, which would join points of different groups",
        ])

        // One value for each X value is a line of its own.
        let sums = try chart(Request(kind: .line, x: 0, y: 1, split: 2, combine: .sum), rows)
        #expect(sums.unjoinedSeries == nil)
        #expect(ResultChartCard.lineStyles(of: sums).allSatisfy { $0.lineWidth == 2 })
        let joined = sums.points.filter { $0.series == 11 }
        #expect(joined.map(\.label) == ["0", "1", "2", "3", "4", "5"])
        #expect(ResultChartText.notices(for: sums, isCutOff: false) == ["The 3 smallest groups are drawn as one, Other"])

        let few = rows.filter { $0[2] != .text("g12") && $0[2] != .text("g13") }
        #expect(try chart(Request(kind: .line, x: 0, y: 1, split: 2), few).unjoinedSeries == nil)
        #expect(try chart(Request(kind: .scatter, x: 0, y: 1, split: 2), rows).unjoinedSeries == nil)
    }

    /// "Other" is an everyday name for a group. Marks of one name are drawn
    /// as one group, so the group that holds the smallest ones takes
    /// another name then.
    @Test func aGroupOfTheResultNamedOtherStaysApartFromTheSmallestGroups() throws {
        var rows: [[BerryValue]] = []
        for group in 0 ..< 14 {
            for _ in 0 ..< (group == 0 ? 20 : 15 - group) { rows.append([.int(1), .int(1), .text(group == 0 ? "Other" : "g\(group)")]) }
        }

        let made = try chart(Request(x: 0, y: 1, split: 2, combine: .average), rows)
        #expect(made.series.count == ResultChart.seriesLimit)
        #expect(Set(made.series).count == ResultChart.seriesLimit)
        #expect(made.series.first == "Other")
        #expect(made.series.last == "Other (3)")
        #expect(made.points.map(\.y) == Array(repeating: 1, count: ResultChart.seriesLimit))
    }

    @Test func aGroupWithoutANameIsCalledNULL() throws {
        let made = try chart(Request(x: 0, y: 1, split: 2), [[.int(1), .int(1), .null], [.int(2), .int(1), .text("a")]])

        #expect(made.series == ["NULL", "a"])
    }

    // MARK: Histogram

    @Test func aHistogramCountsTheValuesInClassesOfEqualWidth() throws {
        let values: [BerryValue] = [.int(0), .int(1), .int(2), .int(9), .int(10), .double(10), .int(20), .int(40), .null, .text("x")]
        let made = try chart(Request(kind: .histogram, x: 0, y: 0), values.map { [$0] })

        #expect(made.categories == ["0 – 10", "10 – 20", "20 – 30", "30 – 40"])
        #expect(made.points.map(\.y) == [4, 2, 1, 1])
        #expect(made.rowsLeftOut == 2)
        #expect(ResultChartText.title(Request(kind: .histogram, x: 0, y: 0), columns: ["age"]) == "Histogram of age")
    }

    /// The distance between the largest numbers a `Double` holds is
    /// infinite, and an index made from it would end the app.
    @Test func aHistogramOfTheLargestNumbersHasItsClasses() throws {
        let made = try chart(Request(kind: .histogram, x: 0, y: 0), [[.double(-1.7e308)], [.double(0)], [.double(1.7e308)]])

        #expect(made.points.map(\.y) == [1, 1, 1])
        #expect(made.categories.allSatisfy { $0.count < 30 })
        #expect(Set(made.categories).count == 3)
    }

    @Test func aHistogramOfOneValueHasOneClass() throws {
        let made = try chart(Request(kind: .histogram, x: 0, y: 0), [[.int(5)], [.int(5)]])

        #expect(made.points.map(\.y) == [2])
    }

    // MARK: Large results

    /// A mark for every row would make the window stand still, so only some
    /// of the points are drawn, and the chart says so.
    @Test(.timeLimit(.minutes(1)))
    func aHundredThousandRowsBecomeAChartThatCanBeDrawn() throws {
        let rows: [[BerryValue]] = (0 ..< 100_000).map { [.int(Int64($0)), .double(Double($0 % 977)), .text("g\($0 % 40)")] }

        let every = try chart(Request(kind: .scatter, x: 0, y: 1, split: 2), rows)
        #expect(every.pointCount == 100_000)
        // Each group keeps its share, from its first point to its last.
        for series in every.series.indices {
            let own = every.points.filter { $0.series == series }
            #expect(own.count == 166)
            #expect(own.first?.position == Double(series))
        }
        #expect(every.points.count == 166 * ResultChart.seriesLimit)
        #expect(every.points.first?.position == 0)
        #expect(every.points.last?.position == 99_999)
        #expect(every.series.count == ResultChart.seriesLimit)
        #expect(ResultChartText.notices(for: every, isCutOff: false) == [
            "\(1992.formatted()) of \(100_000.formatted()) points drawn, evenly spaced", "The 29 smallest groups are drawn as one, Other",
        ])

        let summed = try chart(Request(kind: .bar, x: 2, y: 1, combine: .sum), rows)
        #expect(summed.points.count == 40)
        // In steps: Swift 6.1 gives up on it as one expression.
        let values: [Double] = rows.compactMap { $0[1].numericValue }
        let total: Double = values.reduce(0, +)
        #expect(summed.points.map(\.y).reduce(0, +) == total)
    }

    @Test func aCancelledTaskGetsNoChart() async {
        let rows: [[BerryValue]] = (0 ..< 20_000).map { [.int(Int64($0)), .int(1)] }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return ResultChart.make(Request(x: 0, y: 1), rows: rows)
        }

        #expect(await task.value == nil)
    }

    // MARK: Names under the axis

    /// Sum of 1 for each name, as bars.
    private func bars(_ names: [String]) throws -> ResultChart {
        try chart(Request(x: 0, y: 1, combine: .sum), names.map { [.text($0), .int(1)] })
    }

    /// A pane of 520 points has room for about 70 letters.
    @Test func everyBarHasANameWhereLongOnesLeaveMostWithout() throws {
        let companies = try bars((1 ... 9).map { "Công ty Trách nhiệm hữu hạn Thương mại và Dịch vụ số \($0)" })

        let names = ResultChartText.axisNames(of: companies, kind: .bar, letters: 70)
        #expect(names == .init(places: Array(0 ..< 9), length: 7))
        #expect(ResultChartText.short(companies.categories[2], to: names.length) == "Cô…số 3")

        // Four letters would tell nobody anything.
        let narrow = ResultChartText.axisNames(of: companies, kind: .bar, letters: 38)
        #expect(narrow.length == 24)
        #expect(narrow.places.count == 1)
        #expect(ResultChartText.short(companies.categories[2], to: 24) == "Công ty Trá…Dịch vụ số 3")
    }

    /// Ten names of seven letters fill 70 letters to the last one.
    @Test func shortenedNamesDoNotTouch() throws {
        let products = try bars("ABCDEFGHIJ".map { "PRODUCT-NAME-\($0)" })

        let names = ResultChartText.axisNames(of: products, kind: .bar, letters: 70)
        #expect(names == .init(places: Array(0 ..< 10), length: 6))
        #expect(ResultChartText.axisNames(of: products, kind: .bar, letters: 75).length == 7)
    }

    @Test func namesThatFitStayWhole() throws {
        let names = ResultChartText.axisNames(of: try bars(["paid", "open", "refunded"]), kind: .bar, letters: 70)

        #expect(names == .init(places: [0, 1, 2], length: 8))
    }

    /// Two bars under one name would be worse than one without.
    @Test func namesThatWouldLookAlikeAreNotShortened() throws {
        let stores = try bars((0 ..< 9).map { "Cửa hàng số \($0) ở Hà Nội" })

        let names = ResultChartText.axisNames(of: stores, kind: .bar, letters: 70)
        #expect(names.length == 22)
        #expect(names.places.count < 5)
    }

    /// `100…1999` would name another range than `1000-1999`.
    @Test(arguments: [
        "#000-#999", "#,000-#,999", "#000 - #999", "v#.10.12-rc", "Quarter 2026-0#", "Store number 1234#", "from -#500",
        "# 000 000 VND", "#0k-#5k each",
    ])
    func aNumberInANameIsNotCut(form: String) throws {
        let names: [String] = (1 ... 9).map { form.replacingOccurrences(of: "#", with: "\($0)") }
        let made = try bars(names)
        #expect(made.scale == .category)
        let shown = ResultChartText.axisNames(of: made, kind: .bar, letters: 73)
        #expect(shown.length == names[0].count)
        #expect(shown.places.count < 9)
        #expect(ResultChartText.short(names[0], to: shown.length) == names[0])
    }

    /// Whole or not at all, where a name has to be shortened.
    @Test(arguments: [
        ("Store number 12340", 8, "Sto…"), ("1000-1999", 8, "…"), ("Paid in 2026-01-31", 9, "Pai…"),
        ("from 1,000 to -500", 8, "fro…-500"), ("a loss of -500", 8, "a l…-500"), ("a loss of -500", 6, "a …"),
        ("release 1 of v1.10", 10, "rele…v1.10"), ("release of v1.10", 6, "re…"), ("costs -$1500 now", 12, "costs… now"),
        ("2024 and then 2025", 10, "… 2025"), ("SKU-A-0001", 7, "SK…0001"), ("growth of 15%", 6, "gr…15%"),
    ])
    func aShortenedNameHoldsNoPartOfANumber(name: String, length: Int, expected: String) {
        #expect(ResultChartText.short(name, to: length) == expected)
    }

    /// 35 letters, of which 24 cannot show both moments.
    @Test func aRangeOfMomentsStaysWhole() throws {
        let hours = try bars((1 ... 8).map { "2026-01-01 0\($0):00 - 2026-01-01 0\($0 + 1):00" })
        #expect(hours.scale == .category)
        let names = ResultChartText.axisNames(of: hours, kind: .bar, letters: 70)
        #expect(names.length == 35)
        #expect(!names.places.isEmpty)

        // A list of numbers that no axis holds is left out, not cut.
        let numbers = Array(repeating: "7", count: 60).joined(separator: ",")
        let lists = try bars((1 ... 9).map { "List \($0): \(numbers)" })
        let shown = ResultChartText.axisNames(of: lists, kind: .bar, letters: 70)
        #expect(shown.length == 48)
        #expect(ResultChartText.short(lists.categories[0], to: shown.length) == "List 1: …")
    }

    @Test func daysAndClassesKeepTheirMiddle() throws {
        let days = try bars((1 ... 12).map { String(format: "2024-03-%02d", $0) })
        #expect(days.scale == .date)
        let underDays = ResultChartText.axisNames(of: days, kind: .bar, letters: 80)
        #expect(underDays.length == 10)
        #expect(underDays.places.count <= 6)

        let values: [[BerryValue]] = (0 ..< 200).map { [.null, .double(Double($0) * 1.37)] }
        let classes = try chart(Request(kind: .histogram, x: 0, y: 1), values)
        let underClasses = ResultChartText.axisNames(of: classes, kind: .histogram, letters: 70)
        #expect(underClasses.length == min(24, classes.categories.map(\.count).max() ?? 0))
        #expect(underClasses.places.count < classes.categories.count)
    }

    // MARK: Words

    @Test func theTitleNamesWhatIsDrawn() {
        let columns = ["month", "status", "total"]

        #expect(ResultChartText.title(Request(x: 0, y: 2), columns: columns) == "total by month")
        #expect(ResultChartText.title(Request(x: 0, y: 2, split: 1, combine: .sum), columns: columns) == "Sum of total by month, split by status")
        #expect(ResultChartText.title(Request(x: 0, y: 2, combine: .count), columns: columns) == "Count of total by month")
    }

    @Test(arguments: ["en", "vi"])
    func theTextsAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in [
            "Bar", "Line", "Scatter", "Histogram", "Every row", "Sum", "Average", "Minimum", "Maximum", "Count", "Rows", "Other",
            "Sum of %@", "Average of %@", "Minimum of %@", "Maximum of %@", "Count of %@", "Histogram of %@", "%@ by %@",
            "%@, split by %@", "Based on the first %lld rows", "1 row without a value left out",
            "%lld rows without a value left out", "%lld of %lld points drawn, evenly spaced",
            "The %lld smallest groups are drawn as one, Other",
            "The %lld smallest groups are drawn as one, Other, without a line, which would join points of different groups", "Bar chart", "Line chart", "Scatter chart", "%lld points",
            "Values from %@ to %@", "Groups: %@", "Split by", "Combine", "None", "Value", "Copy as Picture", "Save as PNG…",
            "Picture copied.", "The picture could not be made.", "Picture saved.", "Drawing the chart…",
            "Nothing to draw", "No row has a value in the chosen columns. Choose other columns, or Count to count rows.",
            "This result has no rows to draw.",
            "Excel workbook (.xlsx)", "Numbers and dates that a spreadsheet cannot hold exactly were written as text in: %@",
            "The result has %lld columns, and a sheet holds 16,384. Nothing was written. Export as CSV or JSON instead.",
            "The result has more rows than the 1,048,575 that fit on a sheet under the column names. Nothing was written. Export as CSV or JSON instead.",
            "Row %lld of “%@” holds %lld characters, and a cell holds 32,767. Nothing was written. Export as CSV or JSON instead.",
            "The result is larger than the 4 GB a workbook can be. Nothing was written. Export as CSV or JSON instead.",
        ] {
            #expect(strings[key] != nil, "\(key)")
        }
    }
}
