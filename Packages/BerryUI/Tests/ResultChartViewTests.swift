import AppKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Orders by month and status, the result the split is for.
@MainActor
enum ChartSamples {
    static let columns = ["month", "status", "total", "note"].map { ColumnMeta(name: $0, declaredType: "") }

    static let orders: [[BerryValue]] = {
        var rows: [[BerryValue]] = []
        for month in 1 ... 12 {
            for (place, status) in ["paid", "open", "refunded"].enumerated() {
                let total = Double((month * 37 + place * 53) % 90 + 20 - place * 6)
                rows.append([.text(String(format: "2024-%02d", month)), .text(status), .double(total), .text("n")])
            }
        }
        return rows + [[.text("2024-06"), .text("paid"), .null, .text("n")]]
    }()

    static func model(
        _ rows: [[BerryValue]] = orders, isCutOff: Bool = false, _ change: (inout ResultChart.Request) -> Void = { _ in }
    ) async -> ResultChartModel {
        let model = ResultChartModel(columns: columns, rows: rows, isCutOff: isCutOff, pasteboard: .withUniqueName())
        change(&model.request)
        model.start()
        await model.waitUntilLoaded()
        return model
    }

    /// The tab of a chart of these rows, drawn. No query tab stands behind it.
    static func tab(
        _ rows: [[BerryValue]] = orders, isCutOff: Bool = false, title: String = "Revenue by month",
        sql: String = "SELECT to_char(ordered_at, 'YYYY-MM') AS month, status, sum(total) AS total, note FROM orders GROUP BY 1, 2, 4",
        _ change: (inout ResultChart.Request) -> Void = { _ in }
    ) async -> ChartTabState {
        let buffer = ResultBuffer(now: { ObjectSamples.day }), columns = Self.columns
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(columns))
            continuation.yield(.rows(rows))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        let result = EditorResult(sql: sql, buffer: buffer, origin: .run, sessionID: nil, rowLimit: isCutOff ? rows.count : nil)
        let state = ChartTabState(
            result, in: EditorDocument(title: title), driver: .postgres, pasteboard: .withUniqueName()
        )
        change(&state.model.request)
        state.model.start()
        await state.model.waitUntilLoaded()
        return state
    }
}

@MainActor
@Suite("Visualize Result")
struct ResultChartViewTests {
    @Test func theFirstChartSuitsTheResult() {
        let rows: [[BerryValue]] = [[.text("an"), .int(1)], [.text("binh"), .int(2)]]

        #expect(ResultChartModel.firstRequest(columnCount: 2, rows: rows) == .init(x: 0, y: 1, combine: .sum))
        // Counts by year: both columns are numbers, and the year is the axis.
        let years: [[BerryValue]] = [[.int(2023), .int(40)], [.int(2024), .int(55)]]
        #expect(ResultChartModel.firstRequest(columnCount: 2, rows: years) == .init(x: 0, y: 1, combine: .sum))
        let orders: [[BerryValue]] = [[.int(1), .text("an"), .double(12.5)]]
        #expect(ResultChartModel.firstRequest(columnCount: 3, rows: orders) == .init(x: 0, y: 2, combine: .sum))
        #expect(ResultChartModel.firstRequest(columnCount: 2, rows: [[.int(1), .text("an")]]) == .init(x: 1, y: 0, combine: .sum))
        #expect(ResultChartModel.firstRequest(columnCount: 2, rows: [[.text("a"), .text("b")]]) == .init(x: 0, y: 1, combine: .count))
        #expect(ResultChartModel.firstRequest(columnCount: 1, rows: [[.int(1)]]) == .init(kind: .histogram, x: 0, y: 0))
    }

    /// Making a model is cheap; the rows are read when it starts.
    @Test func theRowsAreReadWhenTheChartStarts() async {
        let model = ResultChartModel(columns: ChartSamples.columns, rows: ChartSamples.orders, isCutOff: false, pasteboard: .withUniqueName())
        #expect(!model.isLoading)

        model.start()
        #expect(model.isLoading)
        await model.waitUntilLoaded()
        #expect(model.chart?.points.count == 12)
    }

    /// Bars of one X value stand one on another, which is their sum.
    @Test func barsAlwaysCombineTheirRows() async {
        let model = await ChartSamples.model { $0 = .init(kind: .scatter, x: 0, y: 2) }
        #expect(model.request.combine == .none)

        model.request.kind = .bar
        #expect(model.request.combine == .sum)
        model.request.combine = .none
        #expect(model.request.combine == .sum)
        await model.waitUntilLoaded()
        #expect(model.chart?.points.count == 12)
    }

    /// The tab is there before the chart: the rows are read on another
    /// thread, and what comes back is small enough to draw.
    @Test(.timeLimit(.minutes(5)))
    func aLargeResultIsReadAwayFromTheMainActor() async throws {
        let rows: [[BerryValue]] = (0 ..< 100_000).map { [.int(Int64($0)), .text("g\($0 % 5)"), .double(Double($0 % 977)), .null] }
        let model = ResultChartModel(columns: ChartSamples.columns, rows: rows, isCutOff: true, pasteboard: .withUniqueName())
        model.request = .init(kind: .scatter, x: 0, y: 2)

        #expect(model.isLoading)
        #expect(model.chart == nil)
        await model.waitUntilLoaded()
        let chart = try #require(model.chart)
        #expect(!model.isLoading)
        #expect(chart.pointCount == 100_000)
        #expect(chart.points.count == ResultChart.pointLimit)
        #expect(chart.points.last?.position == 99_999)
    }

    @Test func aChangedRequestGivesAnotherChart() async throws {
        let model = await ChartSamples.model()
        #expect(model.request == .init(x: 0, y: 2, combine: .sum))
        #expect(model.chart?.points.count == 12)

        model.request.split = 1
        #expect(model.isLoading)
        await model.waitUntilLoaded()

        #expect(model.chart?.series == ["paid", "open", "refunded"])
        #expect(model.chart?.points.count == 36)
        #expect(model.drawn == model.request)
    }

    @Test func thePictureGoesToThePasteboardWithItsNotices() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        let model = ResultChartModel(columns: ChartSamples.columns, rows: ChartSamples.orders, isCutOff: true, pasteboard: pasteboard)
        model.request.split = 1
        await model.waitUntilLoaded()

        model.copyPicture()

        let png = try #require(pasteboard.data(forType: .png))
        let image = try #require(NSBitmapImageRep(data: png))
        #expect(image.pixelsWide == 1600)
        #expect(image.pixelsHigh == 1000)
        #expect(model.message == "Picture copied.")
        // Opaque, and on white whatever the appearance of the window.
        let corner = try #require(image.colorAt(x: 2, y: 2)?.usingColorSpace(.deviceRGB))
        #expect(corner.redComponent > 0.99 && corner.greenComponent > 0.99 && corner.blueComponent > 0.99 && corner.alphaComponent == 1)
        // The notice of the row limit is drawn into the picture: the same
        // chart without it gives another one.
        let whole = await ChartSamples.model { $0.split = 1 }
        #expect(whole.chart == model.chart)
        #expect(whole.picture() != png)
    }

    @Test func thePictureIsSavedAsPNG() async throws {
        let model = await ChartSamples.model()
        let file = URL(fileURLWithPath: NSTemporaryDirectory() + "berry-chart-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }

        model.savePicture { nil }
        #expect(model.message == nil)

        model.savePicture { file }
        #expect(try Data(contentsOf: file).prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        #expect(model.message == "Picture saved.")

        model.savePicture { URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/chart.png") }
        #expect(model.message != "Picture saved.")
        #expect(model.message?.isEmpty == false)
    }

    @Test func nothingIsCopiedWithoutAChart() async {
        let pasteboard = NSPasteboard.withUniqueName()
        let model = ResultChartModel(
            columns: ChartSamples.columns, rows: [[.text("a"), .text("s"), .null, .null]], isCutOff: false, pasteboard: pasteboard
        )
        model.request.y = 2
        await model.waitUntilLoaded()

        #expect(!model.canCopy)
        model.copyPicture()
        #expect(pasteboard.data(forType: .png) == nil)
        #expect(model.message == "The picture could not be made.")
    }
}

/// Every state of a chart tab and the end of a workbook export, for a
/// person to look at.
@MainActor
@Suite("Result chart pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ResultChartPictures {
    private static let size = CGSize(width: 900, height: 600)
    private static let small = CGSize(width: 520, height: 420)
    /// The narrowest pane a window can have.
    private static let narrowest = CGSize(width: 320, height: 480)

    private func write(_ name: String, _ tab: ChartTabState, size: CGSize = size, looks: [ViewSnapshot.Look] = [.light]) async throws {
        try await ViewSnapshot.write(name, size: size, looks: looks, settle: .milliseconds(400), ChartTabView(state: tab))
    }

    /// The picture as it is copied, and once more without its colours.
    private func writePicture(_ name: String, _ model: ResultChartModel) throws {
        let folder = try #require(ViewSnapshot.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let png = try #require(model.picture())
        try png.write(to: folder.appendingPathComponent("\(name).copied.png"))
        let image = try #require(NSBitmapImageRep(data: png)?.cgImage)
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let gray = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
        try #require(gray.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name).gray.png"))
    }

    @Test func kindsOfChart() async throws {
        for kind in ResultChart.Kind.allCases {
            let tab = await ChartSamples.tab(isCutOff: true) { request in
                request.kind = kind
                request.split = 1
            }
            try await write("chart-\(kind.rawValue)-split", tab, looks: ViewSnapshot.Look.allCases)
            try writePicture("chart-\(kind.rawValue)-split", tab.model)
        }
        try await write("chart-bar-plain", await ChartSamples.tab())
        try await write("chart-line-narrow", await ChartSamples.tab { $0.kind = .line }, size: Self.small)
        try await write("chart-bar-split-narrow", await ChartSamples.tab(isCutOff: true) { $0.split = 1 }, size: Self.small)
        try await write(
            "chart-narrowest", await ChartSamples.tab(isCutOff: true, title: "Doanh thu theo tháng của tất cả các cửa hàng") { $0.split = 1 },
            size: Self.narrowest, looks: ViewSnapshot.Look.allCases
        )
    }

    /// Thirteen groups without their colours, times and long names under
    /// bars in a small pane, and totals of nine digits.
    @Test func manyGroupsLongNamesAndLargeTotals() async throws {
        var groups: [[BerryValue]] = []
        for group in 0 ..< 14 {
            for x in 0 ..< 6 { groups.append([.int(Int64(x)), .text("group \(group)"), .double(Double(group * 3 + x)), .null]) }
        }
        for kind in [ResultChart.Kind.scatter, .line, .bar] {
            let tab = await ChartSamples.tab(groups) { $0 = .init(kind: kind, x: 0, y: 2, split: 1, combine: kind == .bar ? .sum : .none) }
            try await write("chart-13-groups-\(kind.rawValue)", tab, size: Self.small)
            try writePicture("chart-13-groups-\(kind.rawValue)", tab.model)
        }
        let start = Date(timeIntervalSince1970: 1_704_067_200)
        func bars(_ count: Int, _ x: (Int) -> BerryValue) -> [[BerryValue]] {
            (0 ..< count).map { [x($0), .text("s"), .double(Double($0 % 7 + 1) * 150_000_000), .null] }
        }
        let times = bars(30) { .timestamp(start.addingTimeInterval(Double($0) * 5_400), hasTimezone: false) }
        try await write("chart-times-under-bars", await ChartSamples.tab(times), size: Self.small)
        let months = bars(12) { .timestamp(start.addingTimeInterval(Double($0) * 86_400 * 31), hasTimezone: true) }
        try await write("chart-months-under-bars", await ChartSamples.tab(months), size: Self.small)
        let names = bars(9) { .text("Công ty Trách nhiệm hữu hạn Thương mại và Dịch vụ số \($0 + 1)") }
        try await write("chart-long-names-under-bars", await ChartSamples.tab(names), size: Self.small)
    }

    @Test func statesWithoutAChart() async throws {
        try await write("chart-no-rows", await ChartSamples.tab([]))
        try await write("chart-no-values", await ChartSamples.tab { $0.y = 3 })
        let tab = await ChartSamples.tab()
        tab.model.copyPicture()
        try await write("chart-copied", tab)
    }

    /// The query tab ran again after the chart was opened.
    @Test func aNewerResult() async throws {
        let document = EditorDocument(title: "Revenue by month")
        let state = try await ChartTabTests.chart(in: document, ["10", "20", "15"])
        try await ChartTabTests.load(["10", "20", "15", "40"], in: document)
        await state.model.waitUntilLoaded()
        try await write("chart-newer-result", state, looks: ViewSnapshot.Look.allCases)
        try await write("chart-newer-result-narrow", state, size: Self.narrowest)
    }

    @Test func manyRowsAndManyGroups() async throws {
        let rows = (0 ..< 100_000).map { (row: Int) -> [BerryValue] in
            let value: Double = Double((row * 7919) % 977) + Double(row) / 500
            return [.int(Int64(row)), .text("group \(row % 40)"), .double(value), .null]
        }
        let clock = ContinuousClock()
        let start = clock.now
        let scatter = await ChartSamples.tab(rows, isCutOff: true) { $0 = .init(kind: .scatter, x: 0, y: 2) }
        let reading = clock.now - start
        try await write("chart-100000-scatter", scatter)
        let drawing = clock.now - start - reading
        let split = await ChartSamples.tab(rows) { $0 = .init(kind: .line, x: 0, y: 2, split: 1) }
        try await write("chart-100000-line-groups", split)
        try writePicture("chart-100000-line-groups", split.model)
        let folder = try #require(ViewSnapshot.folder)
        try Data("100,000 rows: read in \(reading), drawn with the wait of the picture in \(drawing)\n".utf8)
            .write(to: folder.appendingPathComponent("chart-timing.txt"))
    }

    @Test func theEndOfAWorkbookExport() async throws {
        let buffer = ResultBuffer()
        let columns = ["id", "big_id", "exact_total"].map { ColumnMeta(name: $0, declaredType: "") }
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(columns))
            continuation.yield(.rows([[.int(1), .int(1_234_567_890_123_456_789), .decimal("0.12345678901234567890")]]))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        let source = ExportSource(kind: .statement, buffer: buffer, query: nil, loadedRowsOnlyReason: nil, offersEveryRowFirst: false)
        let file = URL(fileURLWithPath: NSTemporaryDirectory() + "berry-workbook-\(UUID().uuidString).xlsx")
        defer { try? FileManager.default.removeItem(at: file) }

        let run = ExportRun()
        run.start(source.rows(everyRow: false), to: ExportDestination(url: file, format: .xlsx(sheetName: "orders")))
        await run.waitUntilFinished()
        try await ViewSnapshot.write(
            "export-workbook-finished", size: CGSize(width: 400, height: 220), looks: ViewSnapshot.Look.allCases,
            ExportSheet(source: source, run: run)
        )
    }
}
