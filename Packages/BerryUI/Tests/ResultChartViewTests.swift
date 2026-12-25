import AppKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Orders by month and status, the result the split is for.
@MainActor
private enum ChartSamples {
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
        await model.waitUntilLoaded()
        return model
    }
}

@MainActor
@Suite("Visualize Result")
struct ResultChartViewTests {
    @Test func theFirstChartSuitsTheResult() {
        let rows: [[BerryValue]] = [[.text("an"), .int(1)], [.text("binh"), .int(2)]]

        #expect(ResultChartModel.firstRequest(columnCount: 2, rows: rows) == .init(x: 0, y: 1))
        // A customer with several orders gets their total.
        #expect(ResultChartModel.firstRequest(columnCount: 2, rows: rows + rows) == .init(x: 0, y: 1, combine: .sum))
        #expect(ResultChartModel.firstRequest(columnCount: 2, rows: [[.int(1), .text("an")]]) == .init(x: 1, y: 0))
        #expect(ResultChartModel.firstRequest(columnCount: 2, rows: [[.text("a"), .text("b")]]) == .init(x: 0, y: 1, combine: .count))
        #expect(ResultChartModel.firstRequest(columnCount: 1, rows: [[.int(1)]]) == .init(kind: .histogram, x: 0, y: 0))
    }

    /// The sheet is there before the chart: the rows are read on another
    /// thread, and what comes back is small enough to draw.
    @Test(.timeLimit(.minutes(1)))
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

/// Every state of Visualize Result and the end of a workbook export, for a
/// person to look at.
@MainActor
@Suite("Result chart pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ResultChartPictures {
    private static let size = CGSize(width: 760, height: 560)

    private func write(_ name: String, _ model: ResultChartModel, size: CGSize = size, looks: [ViewSnapshot.Look] = [.light]) async throws {
        try await ViewSnapshot.write(name, size: size, looks: looks, settle: .milliseconds(400), VisualizeResultView(model: model, onClose: {}))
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
            let model = await ChartSamples.model(isCutOff: true) { request in
                request.kind = kind
                request.split = 1
            }
            try await write("chart-\(kind.rawValue)-split", model, looks: ViewSnapshot.Look.allCases)
            try writePicture("chart-\(kind.rawValue)-split", model)
        }
        try await write("chart-bar-plain", await ChartSamples.model())
        try await write("chart-line-narrow", await ChartSamples.model { $0.kind = .line }, size: CGSize(width: 640, height: 520))
    }

    @Test func statesWithoutAChart() async throws {
        try await write("chart-no-rows", await ChartSamples.model([]))
        try await write("chart-no-values", await ChartSamples.model { $0.y = 3 })
        let model = await ChartSamples.model()
        model.copyPicture()
        try await write("chart-copied", model)
    }

    @Test func manyRowsAndManyGroups() async throws {
        let rows: [[BerryValue]] = (0 ..< 100_000).map {
            [.int(Int64($0)), .text("group \($0 % 40)"), .double(Double(($0 * 7919) % 977) + Double($0) / 500), .null]
        }
        let clock = ContinuousClock()
        let start = clock.now
        let scatter = await ChartSamples.model(rows, isCutOff: true) { $0.kind = .scatter }
        let reading = clock.now - start
        try await write("chart-100000-scatter", scatter)
        let drawing = clock.now - start - reading
        let split = await ChartSamples.model(rows) { request in
            request.kind = .line
            request.split = 1
        }
        try await write("chart-100000-line-groups", split)
        try writePicture("chart-100000-line-groups", split)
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
