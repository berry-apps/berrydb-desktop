import AppKit
import BerryDiagram
import BerryDriverKit
import CoreGraphics
import CoreText
import Foundation
import Testing

// Drawing benchmark for entity relationship diagrams: one frame of 200 tables
// with 20 columns each at every level of detail, from 100 places of the
// window, into a bitmap of 2880 by 1800 pixels. Opt-in like the rest of this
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
    case .footnote: NSFont.systemFont(ofSize: 11)
    }
    return font as CTFont
}

/// 200 tables with a key to one of the tables before them, and every second
/// one with another key.
private func scene() throws -> DiagramScene {
    let refs = (0..<200).map { TableRef(name: "table_\($0)") }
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
    let model = DiagramModel(details: details, constraints: keys)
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
        let scene = try scene()
        let aids = DiagramAids(selected: isSelecting ? .table(DiagramNodeID(TableRef(name: "table_0"))) : nil)
        let painter = DiagramPainter(fonts: fonts)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 2880, height: 1800, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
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
        print("BENCH diagram drawing zoom=\(zoom)\(isSelecting ? " selecting" : "") \(buildMode): p50 \(milliseconds(times[50])) ms, p95 \(milliseconds(times[95])) ms (budget 8 ms)")
        if buildMode == "release" { #expect(times[95] <= .milliseconds(8), "zoom \(zoom)") }
    }
    /// The files of all 200 tables. A PNG of them is refused, so one is made
    /// at the largest size that fits.
    @Test func files() throws {
        let picture = DiagramPicture(try scene(), painter: DiagramPainter(fonts: fonts))
        let largest = (DiagramPicture.pixelLimit / (picture.size.width * picture.size.height)).squareRoot() * 0.99
        #expect(!picture.fits(scale: 1))
        let files: [(name: String, make: () -> Data?)] = [
            ("PNG", { picture.png(scale: largest) }), ("PDF", { picture.pdf() }), ("SVG", { picture.svg().map { Data($0.utf8) } }),
        ]
        for file in files {
            var data: Data?
            let time = ContinuousClock().measure { data = file.make() }
            print("BENCH diagram file \(file.name) of 200 tables \(buildMode): \(Int(time / .milliseconds(1))) ms, \((data?.count ?? 0) / 1024) KB, most memory so far \(largestFootprint() / 1_048_576) MB")
            #expect(data != nil)
        }
    }
}
