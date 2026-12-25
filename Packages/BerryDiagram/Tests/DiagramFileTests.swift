import AppKit
import BerryDriverKit
import Foundation
import ImageIO
import PDFKit
import Testing

@testable import BerryDiagram

/// What a diagram is saved as.
@Suite("Diagram files")
struct DiagramFileTests {
    private static let painter = DiagramPainter(fonts: .system)

    private func picture(_ sample: DiagramSample) throws -> DiagramPicture {
        DiagramPicture(try sample.scene(), painter: Self.painter)
    }

    private func image(_ png: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// What `draw` draws in the size of `png`. Not in gray, which NSImage
    /// draws no SVG into.
    private func green(of png: CGImage, _ draw: (CGContext, CGRect) -> Void) throws -> [UInt8] {
        let context = try #require(CGContext(
            data: nil, width: png.width, height: png.height, bitsPerComponent: 8, bytesPerRow: png.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        draw(context, CGRect(x: 0, y: 0, width: png.width, height: png.height))
        let bytes = UnsafeRawBufferPointer(start: context.data, count: png.width * png.height * 4)
        return stride(from: 1, to: bytes.count, by: 4).map { bytes[$0] }
    }

    /// The texts of an SVG as a reader gets them, those that are cut whole.
    private func texts(_ svg: String) throws -> [String] {
        try XMLDocument(data: Data(svg.utf8)).nodes(forXPath: "//*[local-name()='text']").map { node in
            try node.nodes(forXPath: "*[local-name()='title']").first?.stringValue ?? node.stringValue ?? ""
        }
    }

    // MARK: PNG

    @Test(arguments: [1, 2, 3] as [CGFloat])
    func aPNGHasTheSizeThatWasAskedFor(scale: CGFloat) throws {
        let picture = try self.picture(.chain)
        let image = try self.image(#require(picture.png(scale: scale)))
        #expect(CGSize(width: image.width, height: image.height) == picture.pixels(scale: scale))
        #expect(picture.pixels(scale: scale) == CGSize(width: picture.size.width * scale, height: picture.size.height * scale))
    }

    /// Not a smaller one in its place.
    @Test func aPNGThatIsTooLargeIsNotMade() throws {
        let picture = DiagramPicture(size: CGSize(width: 5000, height: 4000)) { _, _ in }
        #expect(picture.fits(scale: 1) && !picture.fits(scale: 2))
        #expect(picture.png(scale: 1) != nil)
        #expect(picture.png(scale: 2) == nil)
    }

    // MARK: PDF

    /// Acrobat opens no page that is longer than 14,400 points.
    @Test func aPageIsNeverLongerThanAReaderTakes() throws {
        let picture = try self.picture(.ring(400))
        #expect(picture.size.height > 14_400 || picture.size.width > 14_400)
        let page = try #require(picture.pdf().flatMap(PDFDocument.init(data:))?.page(at: 0))
        let size = page.bounds(for: .mediaBox).size
        #expect(max(size.width, size.height) == 14_400)
        #expect(abs(size.width / size.height - picture.size.width / picture.size.height) < 0.001)
        #expect(page.string?.contains("t0") == true)
    }

    private static let names = [
        "order_items", "order items", "say \"hi\"", "it's", "a < b & c", "<b>_bold_</b>", "đơn hàng", "đơn_hàng_chi_tiết", "注文", "注文_明細",
    ]

    private static let named = DiagramSample("names", details: names.map { name in
        TableDetail(
            ref: TableRef(name: name),
            columns: [ColumnInfo(name: name + "1", declaredType: "text", isNullable: false, defaultValue: nil, isPrimaryKey: true)],
            indexes: [], foreignKeys: []
        )
    }, constraints: [])

    @Test func aPageCanBeSearchedForAnyName() throws {
        let document = try #require(picture(Self.named).pdf().flatMap(PDFDocument.init(data:)))
        for name in Self.names {
            #expect(!document.findString(name, withOptions: []).isEmpty, "\(name)")
            #expect(!document.findString(name + "1", withOptions: []).isEmpty, "\(name)")
        }
    }

    /// Names with an underscore are shapes and not text, and only looking at
    /// them shows whether they are where they belong and the right way up.
    @Test func aPageLooksAsThePNGDoes() throws {
        for sample in [Self.named, .sampleDatabase] {
            let picture = try self.picture(sample)
            let png = try image(#require(picture.png(scale: 2)))
            let page = try #require(picture.pdf().flatMap { CGDataProvider(data: $0 as CFData) }.flatMap(CGPDFDocument.init)?.page(at: 1))
            let expected = try green(of: png) { $0.draw(png, in: $1) }
            let found = try green(of: png) { context, _ in
                context.setFillColor(.white)
                context.fill([CGRect(x: 0, y: 0, width: png.width, height: png.height)])
                context.scaleBy(x: 2, y: 2)
                context.drawPDFPage(page)
            }
            let dark = expected.count { $0 < 128 }
            let different = expected.indices.count { abs(Int(expected[$0]) - Int(found[$0])) > 128 }
            // Fonts and the edges of letters differ from one system to the
            // next: 11 and 15 of 100 on macOS 27. Letters turned upside
            // down gave 62 and 88.
            #expect(dark > 1_000 && Double(different) / Double(dark) < 0.35, "\(sample.name): \(different) of \(dark)")
        }
    }

    /// Each letter is a shape of its own, and a large diagram has a hundred
    /// thousand of them.
    @Test func aShapeIsInTheFileOnce() throws {
        let sample = DiagramSample("many", details: (100..<160).map { number in
            TableDetail(
                ref: TableRef(name: "order_items_\(number)"),
                columns: (100..<105).map {
                    ColumnInfo(name: "customer_number_\($0)", declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: true)
                }, indexes: [], foreignKeys: []
            )
        }, constraints: [])
        let letters = 60 * 15 + 60 * 5 * 19
        let size = try #require(picture(sample).pdf()).count
        // 74 bytes a letter on macOS 27, and 407 with a shape for each one.
        #expect(size < letters * 200, "\(size) bytes for \(letters) letters")
    }

    @Test func anEmojiIsOnThePageToo() throws {
        let sample = DiagramSample("emoji", details: [TableDetail(
            ref: TableRef(name: "🙂_1"),
            columns: [ColumnInfo(name: "id", declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: false)],
            indexes: [], foreignKeys: []
        )], constraints: [])
        let page = try #require(picture(sample).pdf().flatMap(PDFDocument.init(data:))?.page(at: 0))
        let size = page.bounds(for: .mediaBox).size
        let drawn = try #require(page.thumbnail(of: size, for: .mediaBox).tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let isYellow = (0..<drawn.pixelsWide * drawn.pixelsHigh).contains { index in
            guard let color = drawn.colorAt(x: index % drawn.pixelsWide, y: index / drawn.pixelsWide)?.usingColorSpace(.sRGB) else { return false }
            return color.redComponent > 0.8 && color.greenComponent > 0.6 && color.blueComponent < 0.4
        }
        #expect(isYellow)
    }

    // MARK: SVG

    @Test func anSVGHasEveryTextOnce() throws {
        for sample in [Self.named, .sampleDatabase, .selfReference, .hostileNames] {
            let scene = try sample.scene()
            let expected = scene.cards.flatMap { card in
                [card.schema, card.name, card.footnote].compactMap { $0?.string } + card.rows.flatMap { [$0.name.string, $0.type.string] }
            } + [scene.gridTitle?.string].compactMap { $0 }
            let found = try texts(#require(DiagramPicture(scene, painter: Self.painter).svg()))
            // XML has no word for most control characters.
            func readable(_ text: String) -> String { String(String.UnicodeScalarView(text.unicodeScalars.map { $0.value < 0x20 ? "\u{FFFD}" : $0 })) }
            // The reader of the test drops a text of spaces alone.
            func sorted(_ texts: [String]) -> [String] {
                texts.map(readable).filter { !$0.allSatisfy(\.isWhitespace) }.sorted()
            }
            #expect(sorted(found) == sorted(expected), "\(sample.name)")
        }
    }

    /// What is cut on the card is cut in the file, and its title has all of it.
    @Test func aNameThatIsCutIsInTheTitle() throws {
        let long = String(repeating: "a_very_long_name_", count: 8)
        let sample = DiagramSample("long", details: [TableDetail(
            ref: TableRef(name: long),
            columns: [ColumnInfo(name: "id", declaredType: "enum('\(long)')", isNullable: false, defaultValue: nil, isPrimaryKey: true)],
            indexes: [], foreignKeys: []
        )], constraints: [])
        let svg = try #require(picture(sample).svg())
        #expect(svg.contains("<title>\(long)</title>a_very_long_name_"))
        #expect(svg.contains("…</text>"))
        // The end of a type says as much as its start.
        #expect(svg.contains("')</text>"))
    }

    /// Nothing in it is run or fetched, whatever the names are.
    @Test func anSVGHoldsShapesAndTextsOnly() throws {
        let document = try XMLDocument(data: Data(#require(picture(.hostileNames).svg()).utf8))
        let names = Set(try document.nodes(forXPath: "//*").compactMap(\.name))
        #expect(names == ["svg", "path", "text", "title"])
        let attributes = Set(try document.nodes(forXPath: "//@*").compactMap(\.name))
        #expect(attributes.isDisjoint(with: ["href", "xlink:href", "style", "onload"]))
    }

    /// The painter draws both. This finds a part that only one of them got.
    /// Texts are left out: the reader sets them in another font.
    @Test func anSVGLooksAsThePNGDoes() throws {
        for sample in [DiagramSample.sampleDatabase, .selfReference, .compositeKey, .keyStates, .severalSchemas] {
            let picture = try self.picture(sample)
            let png = try image(#require(picture.png(scale: 1)))
            let svg = try #require(picture.svg())
            let drawn = try #require(NSImage(data: Data(svg.utf8)))
            #expect(drawn.size == picture.size)
            let expected = try green(of: png) { $0.draw(png, in: $1) }
            let found = try green(of: png) { context, area in
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                drawn.draw(in: area)
                NSGraphicsContext.restoreGraphicsState()
            }
            var isText = [Bool](repeating: false, count: expected.count)
            for element in try XMLDocument(xmlString: svg).nodes(forXPath: "//*[local-name()='text']").compactMap({ $0 as? XMLElement }) {
                func value(_ name: String) -> Double { element.attribute(forName: name)?.stringValue.flatMap(Double.init) ?? 0 }
                let (left, base, size) = (value("x") + DiagramPicture.margin, value("y") + DiagramPicture.margin, value("font-size"))
                for y in Int(base - size)...Int(base + size / 2) {
                    for x in Int(left) - 1...Int(left + value("textLength")) + 1 where y * png.width + x < isText.count { isText[y * png.width + x] = true }
                }
            }
            let different = expected.indices.count { !isText[$0] && abs(Int(expected[$0]) - Int(found[$0])) > 90 }
            #expect(isText.contains(false))
            #expect(Double(different) / Double(expected.count) < 0.004, "\(sample.name): \(different) of \(expected.count)")
        }
    }
}
