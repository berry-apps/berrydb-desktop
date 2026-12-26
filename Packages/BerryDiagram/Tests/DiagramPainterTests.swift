import BerryDriverKit
import CoreGraphics
import Foundation
import PDFKit
import Testing

@testable import BerryDiagram

@Suite("Palette")
struct DiagramPaletteTests {
    /// The contrast of WCAG 2 (https://www.w3.org/TR/WCAG22/#dfn-contrast-ratio).
    private func contrast(_ one: DiagramColor, _ other: DiagramColor) -> Double {
        func luminance(_ color: DiagramColor) -> Double {
            func linear(_ value: UInt8) -> Double {
                let share = Double(value) / 255
                return share <= 0.04045 ? share / 12.92 : pow((share + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        }
        let (first, second) = (luminance(one), luminance(other))
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    @Test(arguments: [
        DiagramPalette.light, .dark, .picture, .light.withIncreasedContrast, .dark.withIncreasedContrast,
    ])
    func everythingCanBeSeen(palette: DiagramPalette) {
        #expect(contrast(palette.canvas, .init(0xFFFFFF)) > 1 || palette.canvas == DiagramPalette.picture.canvas)
        #expect(contrast(palette.text, palette.card) >= 7)
        #expect(contrast(palette.text, palette.header) >= 7)
        #expect(contrast(palette.text, palette.canvas) >= 7)
        #expect(contrast(palette.secondaryText, palette.card) >= 4.5)
        #expect(contrast(palette.secondaryText, palette.canvas) >= 4.5)
        #expect(contrast(palette.rootText, palette.rootHeader) >= 7)
        #expect(contrast(palette.rootSecondaryText, palette.rootHeader) >= 4.5)
        #expect(contrast(palette.line, palette.canvas) >= 3)
        #expect(contrast(palette.key, palette.card) >= 4.5)
        #expect(contrast(palette.accent, palette.canvas) >= 3 && contrast(palette.accent, palette.card) >= 3)
        #expect(contrast(palette.found, palette.canvas) >= 3 && contrast(palette.found, palette.card) >= 3)
        for ground in [palette.litRow, palette.foundRow] {
            #expect(contrast(palette.text, ground) >= 7)
            #expect(contrast(palette.key, ground) >= 4.5)
            #expect(contrast(palette.secondaryText, ground) >= 4.5)
        }
        for group in palette.groups.indices {
            #expect(contrast(palette.groups[group], palette.card) >= 3)
            #expect(contrast(palette.text, palette.header(ofGroup: group)) >= 7)
        }
    }

    @Test func increasedContrastIncreasesIt() {
        for palette in [DiagramPalette.light, .dark] {
            #expect(contrast(palette.withIncreasedContrast.line, palette.canvas) >= 4.5)
            #expect(contrast(palette.withIncreasedContrast.border, palette.canvas) >= 3)
            #expect(palette.veil > 0 && palette.withIncreasedContrast.veil == 0)
        }
    }
}

@Suite("Drawing")
struct DiagramPainterTests {
    private struct Pixels {
        let context: CGContext

        subscript(x: Int, y: Int) -> DiagramColor? {
            guard let data = context.data, x >= 0, y >= 0, x < context.width, y < context.height else { return nil }
            let pixel = data.advanced(by: y * context.bytesPerRow + 4 * x).assumingMemoryBound(to: UInt8.self)
            return DiagramColor(UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2]))
        }
    }

    /// A ring outside the border, also around a card that is faint or drawn
    /// without its columns, and a ground behind the row.
    @Test func whatASearchFoundIsMarked() throws {
        let scene = try DiagramSample.chain.scene()
        let card = try #require(scene.cards.first { $0.id == DiagramNodeID(TableRef(name: "c")) })
        let palette = DiagramPalette.light
        for (zoom, selected) in [(1, nil), (1, "a"), (0.3, nil)] as [(CGFloat, String?)] {
            let aids = DiagramAids(
                selected: selected.map { .table(DiagramNodeID(TableRef(name: $0))) }, found: [card.id: ["b_id"]]
            )
            let size = CGSize(width: scene.size.width * zoom, height: scene.size.height * zoom)
            let pixels = Pixels(context: try WindowPicture(scene, size: size, zoom: zoom, aids: aids).context)
            func count(_ color: DiagramColor, y: CGFloat) -> Int {
                (0..<Int(2 * size.width)).count { pixels[$0, Int(2 * zoom * y)] == color }
            }
            #expect(count(palette.found, y: card.frame.midY) > 0)
            let row = try #require(card.rows.first { $0.name.string == "b_id" })
            // The card is not one of those that belong to the selection.
            let ground = (selected == nil ? palette : palette.faint).foundRow
            #expect((count(ground, y: row.name.middle + 7) > 100) == (zoom == 1))
        }
    }

    /// At every zoom the edges of the cards and the lines are on whole
    /// pixels. One that is not is blurred over two in a mixed colour.
    @Test(arguments: [0.4, 0.5, 0.67, 0.75, 0.82, 0.93, 1, 1.37, 2, 3] as [CGFloat])
    func edgesAreSharp(zoom: CGFloat) throws {
        let scene = try DiagramSample.chain.scene()
        let size = CGSize(width: (scene.size.width + 20) * zoom, height: (scene.size.height + 20) * zoom)
        let window = try WindowPicture(scene, size: size, zoom: zoom)
        let pixels = Pixels(context: window.context)
        let palette = DiagramPalette.light
        func x(_ point: CGFloat) -> Int { Int(size.width + (point - scene.size.width / 2) * 2 * zoom) }
        func y(_ point: CGFloat) -> Int { Int(size.height + (point - scene.size.height / 2) * 2 * zoom) }

        // Across the side of a header, left of the name.
        let card = try #require(scene.cards.first).frame
        let across = Set((x(card.minX - 5)..<x(card.minX + 6)).compactMap { pixels[$0, y(card.minY + 12)] })
        #expect(across == [palette.canvas, palette.border, palette.header])
        // Down through a line, between the marks at its ends.
        let line = try #require(scene.trunks.first?.strokes.first)
        let left = min(line.points[0].x, line.points[1].x)
        let down = Set((0..<window.context.height).compactMap { pixels[x(left + 15), $0] })
        #expect(down == [palette.canvas, palette.line])
    }

    /// The card of a group has nothing below its header.
    @Test func aHeaderAloneHasFourRoundCorners() throws {
        let ref = TableRef(name: "billing_*")
        let model = DiagramModel(tables: [DiagramTable(id: .init(ref), ref: ref, state: .group)], relationships: [])
        let scene = DiagramScene(try DiagramLayout.arrange(model, measuring: FixedWidthText()), of: model, measuring: FixedWidthText())
        let card = try #require(scene.cards.first).frame
        let pixels = Pixels(context: try WindowPicture(scene, size: scene.size, zoom: 1).context)
        for x in [card.minX * 2, card.maxX * 2 - 1] {
            for y in [card.minY * 2, card.maxY * 2 - 1] { #expect(pixels[Int(x), Int(y)] == DiagramPalette.light.canvas) }
        }
        #expect(pixels[Int(card.midX * 2), Int(card.maxY * 2 - 6)] == DiagramPalette.light.header)
    }

    /// A view draws only what has to be drawn again. That part has to look
    /// as it does in the whole.
    @Test(arguments: [0.3, 0.5, 1] as [CGFloat])
    func aPartLooksAsItDoesInTheWhole(zoom: CGFloat) throws {
        let scene = try DiagramSample.shop.scene()
        let size = CGSize(width: 500, height: 400)
        let whole = Pixels(context: try WindowPicture(scene, size: size, zoom: zoom).context)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 1000, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.clip(to: CGRect(x: 300, y: 200, width: 400, height: 300))
        context.translateBy(x: 500, y: 400)
        context.scaleBy(x: 2 * zoom, y: -2 * zoom)
        context.translateBy(x: -scene.size.width / 2, y: -scene.size.height / 2)
        DiagramPainter(fonts: .system).draw(scene, in: context, palette: .light, zoom: zoom)
        let part = Pixels(context: context)
        // Core Graphics may round the edge of a curve to the next colour level
        // when the clip is another one.
        func isSame(_ one: DiagramColor?, _ other: DiagramColor?) -> Bool {
            guard let one, let other else { return false }
            return zip([one.red, one.green, one.blue], [other.red, other.green, other.blue]).allSatisfy {
                abs(Int($0) - Int($1)) <= 1
            }
        }
        var different = 0
        for x in 300..<700 {
            for y in 300..<600 where !isSame(part[x, y], whole[x, y]) { different += 1 }
        }
        #expect(different == 0)
        #expect(part[10, 10] == DiagramColor(0))
    }

    // MARK: Aids

    /// What a person points at shows by its width and its outline, and not
    /// only by a colour.
    @Test func aLineThatIsPointedAtIsThicker() throws {
        let scene = try DiagramSample.chain.scene()
        let (id, link) = try #require(scene.links.first)
        let line = try #require(link.line?.strokes.first)
        let x = min(line.points[0].x, line.points[1].x) + 15
        func thickness(_ aids: DiagramAids?) throws -> Int {
            let pixels = Pixels(context: try WindowPicture(scene, size: scene.size, zoom: 1, aids: aids).context)
            return (0..<Int(scene.size.height) * 2).count { pixels[Int(x * 2), $0] != DiagramPalette.light.canvas }
        }
        #expect(try thickness(nil) == 3)
        #expect(try thickness(DiagramAids()) == 3)
        #expect(try thickness(DiagramAids(pointed: .keys([id]))) == 5)
    }

    @Test func theRestOfTheDiagramIsFainterWhileATableIsSelected() throws {
        let scene = try DiagramSample.chain.scene()
        func pixels(_ aids: DiagramAids, _ palette: DiagramPalette = .light) throws -> (String) throws -> DiagramColor? {
            let pixels = Pixels(context: try WindowPicture(scene, size: scene.size, zoom: 1, palette: palette, aids: aids).context)
            return { name in
                let frame = try #require(scene.cards.first { $0.name.string == name }).frame
                return pixels[Int(frame.midX * 2), Int((frame.minY + 4) * 2)]
            }
        }
        let plain = try pixels(DiagramAids())
        let selected = DiagramAids(selected: .table(DiagramNodeID(TableRef(name: "b"))))
        let chosen = try pixels(selected)
        for name in ["a", "b", "c"] { #expect(try chosen(name) == plain(name)) }
        let light = DiagramPalette.light
        let faint = light.header.covered(by: light.canvas, share: light.veil)
        for name in ["d", "e"] { #expect(try chosen(name) == faint && plain(name) == light.header) }

        // With increased contrast, nothing gets fainter.
        let contrast = DiagramPalette.light.withIncreasedContrast
        let strong = try pixels(selected, contrast)
        #expect(try strong("e") == pixels(DiagramAids(), contrast)("e"))
    }

    /// It is there to be clicked, which a picture cannot.
    @Test func theMarkOfAKeyWithoutALineIsOnTheScreenOnly() throws {
        let sample = DiagramSample.chain
        let scene = try DiagramSample("without a", details: sample.details.filter { $0.ref.name != "a" }, constraints: sample.constraints).scene()
        let end = try #require(scene.cards.lazy.compactMap { scene.openEnds(of: $0.id).first }.first)
        func isMarked(_ aids: DiagramAids?, zoom: CGFloat = 1) throws -> Bool {
            let size = CGSize(width: (scene.size.width + 60) * zoom, height: (scene.size.height + 60) * zoom)
            let pixels = Pixels(context: try WindowPicture(scene, size: size, zoom: zoom, aids: aids).context)
            func place(_ x: CGFloat, _ y: CGFloat) -> (Int, Int) { (Int((x + 30) * 2 * zoom), Int((y + 30) * 2 * zoom)) }
            let (left, top) = place(end.area.minX, end.area.minY), (right, bottom) = place(end.area.maxX - 1, end.area.maxY)
            return (left..<right).contains { x in (top..<bottom).contains { pixels[x, $0] != DiagramPalette.light.canvas } }
        }
        #expect(try isMarked(DiagramAids()) && !isMarked(nil))
        #expect(try isMarked(DiagramAids(), zoom: 0.5) && !isMarked(DiagramAids(), zoom: 0.3))
    }

    @Test func aPictureSaysNothingOfFolding() throws {
        let sample = DiagramSample.hub(children: 2)
        let content = CardContent(expanded: [DiagramNodeID(TableRef(name: "hub"))])
        let picture = DiagramPicture(try sample.scene(content), painter: DiagramPainter(fonts: .system))
        let pdf = try #require(picture.pdf())
        let text = try #require(PDFDocument(data: pdf)?.string)
        #expect(text.contains("note") && text.contains("2 more columns"))
        #expect(!text.contains("fewer"))
    }

    @Test func everySymbolOfTheLegendLooksDifferent() throws {
        let painter = DiagramPainter(fonts: .system)
        let pictures = try DiagramSymbol.allCases.map { symbol in
            let context = try #require(CGContext(
                data: nil, width: 96, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.translateBy(x: 0, y: 32)
            context.scaleBy(x: 2, y: -2)
            painter.draw(symbol, in: context, palette: .light)
            return Data(bytes: try #require(context.data), count: context.bytesPerRow * context.height)
        }
        #expect(Set(pictures).count == DiagramSymbol.allCases.count)
        #expect(pictures.allSatisfy { $0.contains { $0 != 0 } })
    }

    @Test func theZoomDecidesHowMuchIsDrawn() {
        let zooms: [CGFloat] = [0.1, 0.34, 0.35, 0.59, 0.6, 3]
        #expect(zooms.map(DiagramCloseness.init) == [.names, .names, .keys, .keys, .everything, .everything])
    }

    @Test func aNameIsDividedWhereAPersonWould() {
        #expect(NameLabel.halves(of: "product_suppliers") == ["product_", "suppliers"])
        #expect(NameLabel.halves(of: "price_list_items") == ["price_", "list_items"])
        #expect(NameLabel.halves(of: "OrderItems") == ["Order", "Items"])
        for name in ["", "a", "_a_", "orders", "T1"] { #expect(NameLabel.halves(of: name) == []) }
    }

    /// A name is large enough to read, and one that is said to be on its card
    /// is.
    @Test(arguments: DiagramSample.all, [0.1, 0.2, 0.34] as [CGFloat])
    func namesOnTheirCardsStayThere(sample: DiagramSample, zoom: CGFloat) throws {
        let texts = ShapedTexts(fonts: .system)
        for card in try sample.scene().cards {
            let labels = NameLabel.labels(for: card, zoom: zoom, texts: texts)
            #expect(labels.allSatisfy { $0.scale * 13 * zoom >= 8.99 })
            #expect(labels.allSatisfy { !$0.fits || card.frame.insetBy(dx: -0.01, dy: -0.01).contains($0.frame) })
            #expect(labels.contains { !$0.fits })
        }
    }

    /// At the zoom of an overview every table of a small schema has its name.
    @Test func noNameIsLeftOutOfTheSampleDatabase() throws {
        let scene = try DiagramSample.sampleDatabase.scene()
        let labels = NameLabel.labels(of: scene, zoom: 0.25, texts: ShapedTexts(fonts: .system))
        let missing = Set(scene.cards.indices).subtracting(labels.map(\.card)).map { scene.cards[$0].name.string }
        #expect(missing == [])
    }

    /// Under 35 percent the colour of the schema would be all that tells two
    /// tables of one name apart.
    @Test func tablesOfOneNameHaveTheirSchemaFromAfar() throws {
        let refs = [("sales", "orders"), ("archive", "orders"), ("sales", "customers")].map { TableRef(database: $0, name: $1) }
        let details = refs.map { TableDetail(ref: $0, columns: [], indexes: [], foreignKeys: []) }
        let sample = DiagramSample("two schemas", details: details, constraints: [])
        let scene = try sample.scene()
        func ways(_ card: DiagramScene.Card) -> [[String]] { NameLabel.ways(for: card) }
        #expect(scene.cards.map(ways) == [
            [["archive.orders"], ["archive.", "orders"]], [["customers"]], [["sales.orders"], ["sales.", "orders"]],
        ])
    }

    // MARK: Files

    /// A reader can search a page for a table, also for one with an
    /// underscore in its name.
    @Test func aPageHasItsTextAsText() throws {
        for sample in [DiagramSample.sampleDatabase, .shop] {
            let picture = DiagramPicture(try sample.scene(), painter: DiagramPainter(fonts: .system))
            let data = try #require(picture.pdf())
            let document = try #require(PDFDocument(data: data))
            let page = try #require(document.page(at: 0))
            #expect(page.bounds(for: .mediaBox).size == picture.size)
            let words = Set(try #require(page.string).components(separatedBy: .whitespacesAndNewlines))
            for table in sample.details {
                #expect(words.contains(table.ref.name))
                #expect(!document.findString(table.ref.name, withOptions: []).isEmpty)
                for column in table.columns where column.isPrimaryKey { #expect(words.contains(column.name)) }
            }
        }
    }

    @Test func aPictureHasTwoPixelsForAPoint() throws {
        let picture = DiagramPicture(try DiagramSample.chain.scene(), painter: DiagramPainter(fonts: .system))
        let png = try #require(picture.png())
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == Int(picture.size.width * 2) && image.height == Int(picture.size.height * 2))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        #expect((properties?[kCGImagePropertyDPIWidth] as? Double).map { Int($0.rounded()) } == 144)
    }

    /// A diagram of any size would take gigabytes.
    @Test func aPictureHasALimit() throws {
        let painter = DiagramPainter(fonts: .system)
        let large = DiagramPicture(try DiagramSample.generated(tables: 200, keys: 300, seed: 11).scene(), painter: painter)
        let png = try #require(large.png())
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(CGFloat(image.width * image.height) <= DiagramPicture.pixelLimit * 1.01)
        #expect(CGFloat(image.width) >= large.size.width)
        let endless = DiagramPicture(try DiagramSample.ring(2000).scene(), painter: painter)
        #expect(endless.png() == nil)
    }
}
