import AppKit
import BerryDiagram
import BerryDriverKit
import CoreGraphics
import CoreText
import Foundation
import Testing

// Drawing benchmark for entity relationship diagrams: one frame of 200 tables
// with 20 columns each at every level of detail, from 100 places of the
// window, into a bitmap of 2880 by 1800 pixels. Also the time from what was
// read to the first frame, and 2,000 tables, ten times as many as the app
// shows at once, to see how the time grows. Opt-in like the rest of this
// target. The budget is for a release build; a debug build only reports.

private let benchEnabled = ProcessInfo.processInfo.environment["BERRYDB_BENCH"] != nil

#if DEBUG
private let buildMode = "debug"
#else
private let buildMode = "release"
#endif

private let fonts = DiagramFonts { role in
    let font: NSFont = switch role {
    case .tableName: NSFont.systemFont(ofSize: 13, weight: .semibold)
    case .schemaName: NSFont.systemFont(ofSize: 10)
    case .columnName: NSFont.systemFont(ofSize: 12)
    case .primaryKeyName: NSFont.systemFont(ofSize: 12, weight: .medium)
    case .columnType: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    case .footnote, .note, .noteStrong, .noteEmphasis, .noteCode: NSFont.systemFont(ofSize: 11)
    }
    return font as CTFont
}

/// Tables with a key to one of the tables before them, and every second one
/// with another key.
private func model(tables count: Int) -> DiagramModel {
    let refs = (0..<count).map { TableRef(name: "table_\($0)") }
    func parents(_ index: Int) -> [Int] {
        guard index > 0 else { return [] }
        return index.isMultiple(of: 2) ? [index / 6, index / 2] : [index / 6]
    }
    let details = refs.indices.map { index in
        let keys = parents(index).map { "table_\($0)_id" }
        let names = ["id"] + keys + (keys.count..<19).map { "column_\($0)_of_\(index)" }
        return TableDetail(
            ref: refs[index],
            columns: names.map {
                ColumnInfo(name: $0, declaredType: $0.hasSuffix("id") ? "integer" : "character varying(\($0.count))", isNullable: false, defaultValue: nil, isPrimaryKey: $0 == "id")
            },
            indexes: [], foreignKeys: []
        )
    }
    let keys = refs.indices.flatMap { index in
        parents(index).enumerated().map { ordinal, parent in
            ForeignKeyConstraint(
                source: refs[index], target: refs[parent], ordinal: ordinal,
                pairs: [.init(column: "table_\(parent)_id", referencedColumn: "id")], isEnforced: true, isValidated: true
            )
        }
    }
    return DiagramModel(details: details, constraints: keys)
}

private func scene(tables count: Int) throws -> DiagramScene {
    let model = model(tables: count)
    let layout = try DiagramLayout.arrange(model, options: .init(content: .init(detail: .all)), measuring: fonts)
    return DiagramScene(layout, of: model, measuring: fonts)
}

/// The most memory this process has had.
private func largestFootprint() -> UInt64 {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return result == 0 ? info.ri_lifetime_max_phys_footprint : 0
}

@Suite("Diagram drawing benchmarks", .serialized, .enabled(if: benchEnabled))
struct DiagramDrawingBenchmarks {
    /// With a table selected the cards that belong to it are drawn twice.
    @Test(arguments: [0.1, 0.2, 0.34, 0.35, 0.5, 0.6, 1, 2] as [CGFloat], [false, true])
    func frame(zoom: CGFloat, isSelecting: Bool) throws {
        try scroll(tables: 200, zoom: zoom, isSelecting: isSelecting, budget: .milliseconds(8))
    }

    @Test(arguments: [0.1, 0.35, 1] as [CGFloat])
    func frameOfTwoThousandTables(zoom: CGFloat) throws {
        try scroll(tables: 2_000, zoom: zoom, isSelecting: false, budget: nil)
    }

    /// Layout, scene and one frame of all of it, with the columns in keys,
    /// as a schema opens.
    @Test(arguments: [200, 2_000]) func firstPicture(tables: Int) throws {
        let model = model(tables: tables)
        let context = try context()
        let times = try (0..<5).map { _ in
            try ContinuousClock().measure {
                let layout = try DiagramLayout.arrange(model, options: .init(timeLimit: .seconds(1)), measuring: fonts)
                let scene = DiagramScene(layout, of: model, measuring: fonts)
                context.saveGState()
                defer { context.restoreGState() }
                let zoom = max(0.1, min(1, 1440 / scene.size.width, 900 / scene.size.height))
                context.translateBy(x: 0, y: 1800)
                context.scaleBy(x: 2 * zoom, y: -2 * zoom)
                DiagramPainter(fonts: fonts).draw(scene, in: context, palette: .light, zoom: zoom, aids: DiagramAids())
            }
        }.sorted()
        print("BENCH diagram first picture n=\(tables) \(buildMode): \(String(format: "%.0f", times[2] / .milliseconds(1))) ms")
    }

    /// The groups of a large schema and their layout: 100 areas, in which each
    /// table refers to one before it, and a key between two areas.
    @Test(arguments: [2_000, 20_000]) func overview(tables count: Int) throws {
        let size = count / 100
        let tables = (0..<count).map { TableRef(name: "area\($0 / size)_table\($0 % size)") }
        let keys = tables.indices.dropFirst().map { index in
            let (first, place) = (index - index % size, index % size)
            let parent = place == 0 ? first - size : first + (place - 1) / 6
            return ForeignKeyConstraint(
                source: tables[index], target: tables[parent], ordinal: 1, pairs: [.init(column: "parent_id", referencedColumn: "id")],
                isEnforced: true, isValidated: true
            )
        }
        var (grouping, layout) = ([Duration](), [Duration]())
        for _ in 0..<5 {
            let start = ContinuousClock.now
            let groups = try DiagramGrouping(tables: tables, keys: keys, largest: 200, count: 60)
            grouping.append(ContinuousClock.now - start)
            #expect(groups.groups.count == 60)
            let model = DiagramModel(groups) { "\($0.name ?? "") \($0.tables.count)" }
            layout.append(try ContinuousClock().measure { _ = try DiagramLayout.arrange(model, options: .init(timeLimit: .seconds(1)), measuring: fonts) })
        }
        func milliseconds(_ times: [Duration]) -> String { String(format: "%.0f", times.sorted()[2] / .milliseconds(1)) }
        print("BENCH diagram groups n=\(count) \(buildMode): grouping \(milliseconds(grouping)) ms, layout \(milliseconds(layout)) ms")
    }

    private func context() throws -> CGContext {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        return try #require(CGContext(
            data: nil, width: 2880, height: 1800, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
    }

    private func scroll(tables: Int, zoom: CGFloat, isSelecting: Bool, budget: Duration?) throws {
        let scene = try scene(tables: tables)
        let aids = DiagramAids(selected: isSelecting ? .table(DiagramNodeID(TableRef(name: "table_0"))) : nil)
        let painter = DiagramPainter(fonts: fonts)
        let context = try context()
        let clock = ContinuousClock()
        // The window goes over the diagram row by row, ten places each way.
        let window = CGSize(width: 1440 / zoom, height: 900 / zoom)
        let times = (0..<100).map { place in
            let x = max(0, scene.size.width - window.width) * CGFloat(place % 10) / 9
            let y = max(0, scene.size.height - window.height) * CGFloat(place / 10) / 9
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: 0, y: 1800)
            context.scaleBy(x: 2 * zoom, y: -2 * zoom)
            context.translateBy(x: -x, y: -y)
            // The best of three, because other work on the machine only adds.
            let repeats = (0..<3).map { _ in clock.measure { painter.draw(scene, in: context, palette: .light, zoom: zoom, aids: aids) } }
            return repeats.min() ?? .zero
        }.sorted()
        func milliseconds(_ time: Duration) -> String { String(format: "%.1f", time / .milliseconds(1)) }
        let what = "n=\(tables) zoom=\(zoom)\(isSelecting ? " selecting" : "")"
        let limit = budget.map { " (budget \($0))" } ?? ""
        print("BENCH diagram drawing \(what) \(buildMode): p50 \(milliseconds(times[50])) ms, p95 \(milliseconds(times[95])) ms\(limit)")
        if buildMode == "release", let budget { #expect(times[95] <= budget, "\(what)") }
    }

    /// The files of the whole diagram. A PNG of it is refused, so one is made
    /// at the largest size that fits.
    @Test(arguments: [200, 2_000]) func files(tables: Int) throws {
        let picture = DiagramPicture(try scene(tables: tables), painter: DiagramPainter(fonts: fonts))
        let largest = (DiagramPicture.pixelLimit / (picture.size.width * picture.size.height)).squareRoot() * 0.99
        #expect(!picture.fits(scale: 1))
        let files: [(name: String, make: () -> Data?)] = [
            ("PNG", { picture.png(scale: largest) }), ("PDF", { picture.pdf() }), ("SVG", { picture.svg().map { Data($0.utf8) } }),
        ]
        for file in files {
            var data: Data?
            let time = ContinuousClock().measure { data = file.make() }
            print("BENCH diagram file \(file.name) of \(tables) tables \(buildMode): \(Int(time / .milliseconds(1))) ms, \((data?.count ?? 0) / 1024) KB, most memory so far \(largestFootprint() / 1_048_576) MB")
            #expect(data != nil)
        }
    }
}
