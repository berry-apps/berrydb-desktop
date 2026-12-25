import CoreGraphics
import Foundation
import ImageIO

/// A whole diagram as a file, for a chat, a document or paper.
public struct DiagramPicture: Sendable {
    public static let margin: CGFloat = 24
    /// 40 million pixels take 160 MB while they are drawn.
    public static let pixelLimit: CGFloat = 40_000_000
    /// The longest side of a page that Acrobat opens
    /// (https://opensource.adobe.com/dc-acrobat-sdk-docs/pdfstandards/PDF32000_2008.pdf, Annex C.2).
    private static let pageLimit: CGFloat = 14_400

    /// In points, with the margin.
    public let size: CGSize
    private let draw: @Sendable (_ context: CGContext, _ isPage: Bool) -> Void
    private let writeSVG: (@Sendable () -> String)?

    /// - Parameters:
    ///   - draw: draws in a context of `size` whose y runs up.
    ///   - svg: nil for a picture that is not saved as one.
    public init(
        size: CGSize, svg: (@Sendable () -> String)? = nil, draw: @escaping @Sendable (_ context: CGContext, _ isPage: Bool) -> Void
    ) {
        self.size = size
        self.draw = draw
        writeSVG = svg
    }

    public init(_ scene: DiagramScene, painter: DiagramPainter, palette: DiagramPalette = .picture) {
        let margin = Self.margin
        let size = CGSize(width: scene.size.width + 2 * margin, height: scene.size.height + 2 * margin)
        self.init(size: size, svg: { painter.svg(of: scene, palette: palette, margin: margin) }) { context, isPage in
            context.translateBy(x: margin, y: size.height - margin)
            context.scaleBy(x: 1, y: -1)
            painter.draw(scene, in: context, palette: palette, zoom: 1, isPage: isPage)
        }
    }

    /// - Parameter scale: the pixels for each point.
    public func pixels(scale: CGFloat) -> CGSize {
        CGSize(width: (size.width * scale).rounded(.up), height: (size.height * scale).rounded(.up))
    }

    /// Whether a PNG of this scale can be made.
    public func fits(scale: CGFloat) -> Bool {
        let pixels = self.pixels(scale: scale)
        return pixels.width * pixels.height <= Self.pixelLimit
    }

    /// The picture at two pixels per point, or fewer for a large diagram.
    /// Nil when it is too large even at one.
    public func png() -> Data? {
        // Rounded down, so that whole pixels do not go over the limit.
        let largest = ((Self.pixelLimit / (size.width * size.height)).squareRoot() * 100).rounded(.down) / 100
        return largest >= 1 ? png(scale: min(2, largest)) : nil
    }

    /// Nil when it does not fit.
    public func image(scale: CGFloat) -> CGImage? {
        let pixels = self.pixels(scale: scale)
        guard fits(scale: scale), let context = CGContext(
            data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        draw(context, false)
        return context.makeImage()
    }

    /// Nil when it does not fit.
    public func png(scale: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let image = self.image(scale: scale),
              let file = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        // The size in points, or a document shows the picture larger.
        let density = 72 * scale
        CGImageDestinationAddImage(file, image, [kCGImagePropertyDPIWidth: density, kCGImagePropertyDPIHeight: density] as CFDictionary)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }

    /// One page in the size of the diagram, whose text can be searched and
    /// copied. Nil without a size: the page would be a blank sheet.
    public func pdf() -> Data? {
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, Self.pageLimit / max(size.width, size.height))
        let data = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &page, nil) else {
            return nil
        }
        context.beginPDFPage(nil)
        context.scaleBy(x: scale, y: scale)
        draw(context, true)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    public var hasSVG: Bool { writeSVG != nil }

    /// Its text can be searched and copied too.
    public func svg() -> String? { writeSVG?() }
}
