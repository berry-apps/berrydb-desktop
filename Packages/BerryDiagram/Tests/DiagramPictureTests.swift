import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing

@testable import BerryDiagram

extension DiagramFonts {
    /// The fonts of the app.
    static let system = DiagramFonts { role in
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
}

extension DiagramSample {
    /// The scene as the app would have it, with the system's fonts.
    func scene(_ content: CardContent = CardContent()) throws -> DiagramScene {
        let layout = try DiagramLayout.arrange(model, options: .init(content: content), measuring: DiagramFonts.system)
        return DiagramScene(layout, of: model, root: content.root, measuring: DiagramFonts.system)
    }

    /// The table with those that a key connects it to, as the diagram that is
    /// opened from it has them.
    func around(_ name: String) -> DiagramSample {
        let near = Set(constraints.filter { $0.source.name == name || $0.target.name == name }.flatMap { [$0.source, $0.target] })
        return DiagramSample(
            name + " and its neighbours", details: details.filter { near.contains($0.ref) },
            constraints: constraints.filter { near.contains($0.source) }
        )
    }
}

/// A part of a scene as it is on a screen with two pixels per point.
struct WindowPicture {
    let context: CGContext
    let zoom: CGFloat

    /// - Parameter center: the point of the scene in the middle of the
    ///   window. Nil for the middle of the scene.
    init(
        _ scene: DiagramScene, size: CGSize, zoom: CGFloat, center: CGPoint? = nil, palette: DiagramPalette = .light,
        painter: DiagramPainter = DiagramPainter(fonts: .system), aids: DiagramAids? = nil
    ) throws {
        self.zoom = zoom
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        context = try #require(CGContext(
            data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let center = center ?? CGPoint(x: scene.size.width / 2, y: scene.size.height / 2)
        context.translateBy(x: size.width, y: size.height)
        context.scaleBy(x: 2 * zoom, y: -2 * zoom)
        context.translateBy(x: -center.x, y: -center.y)
        painter.draw(scene, in: context, palette: palette, zoom: zoom, aids: aids)
    }

    /// How the app opens a diagram: all of it, unless that makes the text of
    /// a table's neighbourhood too small to read.
    init(opening scene: DiagramScene, size: CGSize = CGSize(width: 1000, height: 700), palette: DiagramPalette = .light) throws {
        let margin = 2 * DiagramPicture.margin
        let fit = min(1, size.width / (scene.size.width + margin), size.height / (scene.size.height + margin))
        let root = scene.cards.first(where: \.isRoot)?.frame
        if let root, fit < 0.65 {
            try self.init(scene, size: size, zoom: 0.75, center: CGPoint(x: root.midX, y: root.midY), palette: palette)
        } else {
            try self.init(scene, size: size, zoom: fit, palette: palette)
        }
    }

    func png(gray: Bool = false) throws -> Data {
        var image = try #require(context.makeImage())
        if gray {
            let copy = try #require(CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            copy.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            image = try #require(copy.makeImage())
        }
        let data = NSMutableData()
        let file = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(file, image, nil)
        try #require(CGImageDestinationFinalize(file))
        return data as Data
    }
}

/// Where the pictures go to be looked at.
let pictureDirectory = ProcessInfo.processInfo.environment["BERRYDB_DIAGRAM_PICTURES"].map { URL(fileURLWithPath: $0) }

/// Pictures of every sample. With BERRYDB_DIAGRAM_PICTURES set to a
/// directory, they are written there. Whether they are good is for a person
/// to say; no test compares pixels, which differ between versions of macOS.
@Suite("Pictures", .enabled(if: pictureDirectory != nil))
struct DiagramPictureFiles {
    private static let palettes: [(name: String, palette: DiagramPalette)] = [
        ("light", .light), ("dark", .dark), ("light-contrast", .light.withIncreasedContrast),
        ("dark-contrast", .dark.withIncreasedContrast),
    ]

    private func write(_ data: Data, _ name: String) throws {
        let file = try #require(pictureDirectory).appendingPathComponent(name.replacingOccurrences(of: " ", with: "-"))
        try data.write(to: file)
    }

    private static let ordersRoot = CardContent(root: .init(.init(name: "orders")))

    /// What a person sees first, in the size of a window.
    @Test func firstLooks() throws {
        let looks: [(DiagramSample, CardContent)] = [
            (.sampleDatabase.around("orders"), Self.ordersRoot),
            (.hub(children: 20), CardContent(root: .init(.init(name: "hub")))),
            (.sampleDatabase, CardContent()),
        ]
        for (sample, content) in looks {
            let scene = try sample.scene(content)
            for (name, palette) in Self.palettes {
                try write(WindowPicture(opening: scene, palette: palette).png(), "first-\(sample.name)-\(name).png")
            }
            try write(WindowPicture(opening: scene).png(gray: true), "first-\(sample.name)-gray.png")
            let picture = DiagramPicture(scene, painter: DiagramPainter(fonts: .system))
            try write(#require(picture.png()), "copied-\(sample.name).png")
            try write(#require(picture.pdf()), "copied-\(sample.name).pdf")
        }
    }

    /// What is selected has to stand out in every palette, and without colour.
    @Test func aids() throws {
        let sample = DiagramSample.sampleDatabase
        let scene = try sample.scene()
        let key = try #require(sample.model.relationships.first { $0.constraint.source.name == "orders" })
        for (part, target) in [("table", DiagramTarget.table(key.parent)), ("key", .keys([key.id]))] {
            func picture(_ palette: DiagramPalette) throws -> WindowPicture {
                try WindowPicture(scene, size: scene.size, zoom: 1, palette: palette, aids: DiagramAids(selected: target))
            }
            for (name, palette) in Self.palettes { try write(picture(palette).png(), "selected-\(part)-\(name).png") }
            try write(picture(.light).png(gray: true), "selected-\(part)-gray.png")
        }
    }

    /// The whole of each sample at a zoom of each level of detail.
    @Test(arguments: DiagramSample.all)
    func everySample(sample: DiagramSample) throws {
        let scene = try sample.scene()
        for (name, palette) in Self.palettes {
            for zoom in [0.25, 0.5, 1] as [CGFloat] {
                let size = CGSize(
                    width: min(2000, (scene.size.width + 48) * zoom), height: min(1500, (scene.size.height + 48) * zoom)
                )
                try write(WindowPicture(scene, size: size, zoom: zoom, palette: palette).png(), "\(sample.name)-\(Int(zoom * 100))-\(name).png")
            }
        }
    }
}
