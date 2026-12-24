import CoreGraphics
import Foundation
import ImageIO

/// A whole diagram as a file, for a chat, a document or paper.
public struct DiagramPicture: Sendable {
    public static let margin: CGFloat = 24
    /// 40 million pixels take 160 MB while they are drawn.
    public static let pixelLimit: CGFloat = 40_000_000

    private let scene: DiagramScene
    private let painter: DiagramPainter
    private let palette: DiagramPalette

    public init(_ scene: DiagramScene, painter: DiagramPainter, palette: DiagramPalette = .picture) {
        self.scene = scene
        self.painter = painter
        self.palette = palette
    }

    /// In points, with the margin.
    public var size: CGSize {
        CGSize(width: scene.size.width + 2 * Self.margin, height: scene.size.height + 2 * Self.margin)
    }

    /// The picture at two pixels per point, or fewer for a large diagram.
    /// Nil when it is too large even at one.
    public func png() -> Data? {
        let scale = min(2, (Self.pixelLimit / (size.width * size.height)).squareRoot())
        guard scale >= 1, let context = CGContext(
            data: nil, width: Int((size.width * scale).rounded(.up)), height: Int((size.height * scale).rounded(.up)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        draw(in: context, isPage: false)

        let data = NSMutableData()
        guard let image = context.makeImage(),
              let file = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        // The size in points, or a document shows the picture twice as large.
        let density = 72 * scale
        CGImageDestinationAddImage(file, image, [kCGImagePropertyDPIWidth: density, kCGImagePropertyDPIHeight: density] as CFDictionary)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }

    /// One page in the size of the diagram, whose text can be searched and
    /// copied.
    public func pdf() -> Data? {
        let data = NSMutableData()
        var page = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &page, nil) else {
            return nil
        }
        context.beginPDFPage(nil)
        draw(in: context, isPage: true)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private func draw(in context: CGContext, isPage: Bool) {
        context.translateBy(x: Self.margin, y: size.height - Self.margin)
        context.scaleBy(x: 1, y: -1)
        painter.draw(scene, in: context, palette: palette, zoom: 1, isPage: isPage)
    }
}
