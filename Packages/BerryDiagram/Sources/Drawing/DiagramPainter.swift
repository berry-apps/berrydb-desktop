import CoreGraphics
import CoreText
import Foundation

/// Draws a scene into any context whose y runs down: a view, a bitmap or a
/// page. One painter can draw on several threads at once.
public struct DiagramPainter: Sendable {
    private let texts: ShapedTexts

    public init(fonts: DiagramFonts) {
        texts = ShapedTexts(fonts: fonts)
    }

    /// Draws what is inside the clip of the context, and the canvas behind it.
    ///
    /// - Parameters:
    ///   - zoom: the zoom the reader sees the diagram at, which decides how
    ///     much of it is drawn. The context is already scaled.
    ///   - isPage: whether the context is a page, which has no pixels to
    ///     align to, and whose text is to be found and copied.
    public func draw(
        _ scene: DiagramScene, in context: CGContext, palette: DiagramPalette, zoom: CGFloat, isPage: Bool = false
    ) {
        context.saveGState()
        defer { context.restoreGState() }
        Drawing(
            scene: scene, context: context, palette: palette, zoom: zoom, texts: texts,
            grid: PixelGrid(context, isOn: !isPage), clip: context.boundingBoxOfClipPath, isPage: isPage
        ).draw()
    }
}

/// One pass over a scene.
private struct Drawing {
    let scene: DiagramScene
    let context: CGContext
    let palette: DiagramPalette
    let zoom: CGFloat
    let texts: ShapedTexts
    let grid: PixelGrid
    let clip: CGRect
    let isPage: Bool

    private var closeness: DiagramCloseness { DiagramCloseness(zoom: zoom) }

    func draw() {
        context.setFillColor(palette.canvas.cgColor)
        context.fill(clip)
        drawLines()
        var ink = Ink()
        for card in scene.cards where card.frame.intersects(clip) { draw(card, &ink) }
        if let title = scene.gridTitle, closeness != .names { write(title, palette.secondaryText, &ink) }
        context.setFillColor(palette.bar.cgColor)
        fill(ink.bars)
        ink.draw(in: context, grid)
        if closeness == .names { drawNames() }
    }

    /// Fills areas whose edges are between pixels. After the scaling they are
    /// off by a rounding error, for which Core Graphics would smooth every
    /// edge. That takes twice as long and changes nothing.
    private func fill(_ rects: [CGRect]) {
        if grid.isOn { context.setShouldAntialias(false) }
        context.fill(rects)
        if grid.isOn { context.setShouldAntialias(true) }
    }

    // MARK: Lines

    private func drawLines() {
        let width = grid.width(DiagramMetrics.lineWidth)
        let color = palette.line.cgColor
        context.setLineWidth(width)
        context.setStrokeColor(color)
        context.setFillColor(color)
        let showsMarks = closeness != .names
        var lines = Lines()
        for trunk in scene.trunks where trunk.bounds.insetBy(dx: -10, dy: -10).intersects(clip) {
            context.beginPath()
            for stroke in trunk.strokes { add(stroke, width, showsMarks: showsMarks, &lines) }
            if showsMarks {
                for mark in trunk.marks where isNearClip(mark.point) {
                    add(mark, width)
                    // One by one: a path costs by the area it spans, and the
                    // marks of a trunk are far apart.
                    if !isPage { context.strokePath() }
                }
                for place in trunk.strikes where isNearClip(place) {
                    let half = DiagramMetrics.strikeLength / 2 * 0.7
                    context.move(to: CGPoint(x: place.x - half, y: place.y + half))
                    context.addLine(to: CGPoint(x: place.x + half, y: place.y - half))
                }
            }
            context.strokePath()
            guard showsMarks else { continue }
            for junction in trunk.junctions where isNearClip(junction) {
                let (middle, radius) = (grid.middle(junction, width: width), DiagramMetrics.junctionRadius)
                context.fillEllipse(in: CGRect(x: middle.x - radius, y: middle.y - radius, width: 2 * radius, height: 2 * radius))
            }
        }
        fill(lines.straight)
        context.addPath(lines.bends)
        context.fillPath()
    }

    /// The lines of all trunks as areas. To fill them all at once takes a
    /// fraction of the time that stroking a path for each trunk takes.
    private struct Lines {
        var straight: [CGRect] = []
        let bends = CGMutablePath()
    }

    /// Whether a mark, a bend or a dot at the point can be inside the clip.
    private func isNearClip(_ point: CGPoint) -> Bool {
        clip.insetBy(dx: -24, dy: -24).contains(point)
    }

    /// Adds a line to the areas, or on a page to the path to be stroked.
    private func add(_ stroke: DiagramScene.Stroke, _ width: CGFloat, showsMarks: Bool, _ lines: inout Lines) {
        var points = stroke.points.map { grid.middle($0, width: width) }
        if showsMarks {
            // Up to the middle of the mark's own line.
            let overlap = isPage ? 0 : width / 2
            points[0] = moved(points[0], towards: points[1], by: stroke.startInset - overlap)
            let last = points.count - 1
            points[last] = moved(points[last], towards: points[last - 1], by: stroke.endInset - overlap)
        }
        if isPage { context.move(to: points[0]) }
        var start = points[0]
        for index in points.indices.dropFirst().dropLast() {
            let (before, bend, after) = (points[index - 1], points[index], points[index + 1])
            // Two bends share the piece between them.
            let radius = min(DiagramMetrics.bendRadius, distance(before, bend) / 2, distance(bend, after) / 2)
            if !isPage, grid.corner(radius) == 0 {
                let ahead = min(width / 2, distance(before, bend) / 2)
                add(from: start, to: Self.step(from: bend, to: before, by: -ahead), width, &lines)
                start = bend
                continue
            }
            if !isPage {
                let (arrival, departure) = (Self.step(from: bend, to: before, by: radius), Self.step(from: bend, to: after, by: radius))
                // Into the bend by half a line, to end on a whole pixel.
                add(from: start, to: Self.step(from: arrival, to: bend, by: min(width / 2, radius)), width, &lines)
                start = Self.step(from: departure, to: bend, by: min(width / 2, radius))
                if isNearClip(bend) { addBend(from: arrival, around: bend, to: departure, radius: radius, width, lines.bends) }
            } else {
                context.addArc(tangent1End: bend, tangent2End: after, radius: radius)
            }
        }
        let end = points[points.count - 1]
        if isPage { context.addLine(to: end) } else { add(from: start, to: end, width, &lines) }
    }

    /// Adds a quarter of a ring.
    private func addBend(
        from start: CGPoint, around bend: CGPoint, to end: CGPoint, radius: CGFloat, _ width: CGFloat, _ path: CGMutablePath
    ) {
        let center = CGPoint(x: start.x + end.x - bend.x, y: start.y + end.y - bend.y)
        var (first, last) = (
            CGVector(dx: (start.x - center.x) / radius, dy: (start.y - center.y) / radius),
            CGVector(dx: (end.x - center.x) / radius, dy: (end.y - center.y) / radius)
        )
        // All rings turn the same way. Where two overlap at a fork, they would
        // otherwise cancel each other out.
        if first.dx * last.dy - first.dy * last.dx < 0 { swap(&first, &last) }
        let (inside, outside) = (max(radius - width / 2, 0), radius + width / 2)
        let pieces = grid.pieces(ofQuarter: outside)
        func point(_ piece: Int, _ radius: CGFloat) -> CGPoint {
            let angle = CGFloat(piece) / CGFloat(pieces) * .pi / 2
            let (along, across) = (radius * cos(angle), radius * sin(angle))
            return CGPoint(
                x: center.x + first.dx * along + last.dx * across, y: center.y + first.dy * along + last.dy * across
            )
        }
        path.addLines(between: (0...pieces).map { point($0, outside) } + (0...pieces).reversed().map { point($0, inside) })
        path.closeSubpath()
    }

    private func add(from start: CGPoint, to end: CGPoint, _ width: CGFloat, _ lines: inout Lines) {
        let line = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        let isLevel = line.width > line.height
        let rect = line.insetBy(dx: isLevel ? 0 : -width / 2, dy: isLevel ? -width / 2 : 0)
        if rect.intersects(clip) { lines.straight.append(rect) }
    }

    private static func step(from point: CGPoint, to other: CGPoint, by length: CGFloat) -> CGPoint {
        func moved(_ from: CGFloat, _ to: CGFloat) -> CGFloat { to == from ? from : from + (to > from ? length : -length) }
        return CGPoint(x: moved(point.x, other.x), y: moved(point.y, other.y))
    }

    private func moved(_ point: CGPoint, towards other: CGPoint, by length: CGFloat) -> CGPoint {
        guard length > 0 else { return point }
        return CGPoint(x: point.x + (other.x > point.x ? length : -length), y: point.y)
    }

    private func distance(_ one: CGPoint, _ other: CGPoint) -> CGFloat { abs(one.x - other.x) + abs(one.y - other.y) }

    private func add(_ mark: DiagramScene.Mark, _ width: CGFloat) {
        let start = grid.middle(mark.point, width: width)
        func place(_ distance: CGFloat, _ height: CGFloat = 0) -> CGPoint {
            CGPoint(x: start.x + mark.direction * distance, y: start.y + height)
        }
        func addBar(at distance: CGFloat) {
            let x = grid.middle(place(distance), width: width).x
            context.move(to: CGPoint(x: x, y: start.y - mark.reach))
            context.addLine(to: CGPoint(x: x, y: start.y + mark.reach))
        }
        /// A ring, whose outer edge is where the line goes on.
        func addRing() {
            let radius = (mark.ringDiameter - width) / 2
            let middle = place(mark.length - mark.ringDiameter / 2)
            context.addEllipse(in: CGRect(x: middle.x - radius, y: middle.y - radius, width: 2 * radius, height: 2 * radius))
        }
        switch mark.kind {
        case .parent(.exactlyOne):
            addBar(at: DiagramMetrics.firstBar)
            addBar(at: DiagramMetrics.secondBar)
        case .parent(.zeroOrOne), .child(.zeroOrOne):
            addBar(at: DiagramMetrics.firstBar)
            context.move(to: start)
            context.addLine(to: place(mark.length - mark.ringDiameter))
            addRing()
        case .child(.zeroOrMany):
            let tip = place(DiagramMetrics.footLength)
            for height in [-mark.reach, 0, mark.reach] {
                context.move(to: tip)
                context.addLine(to: place(0, height))
            }
            if mark.isOnBranches { addBar(at: 0) }
            addRing()
        }
    }

    // MARK: Cards

    private func draw(_ card: DiagramScene.Card, _ ink: inout Ink) {
        let frame = grid.rect(card.frame)
        let width = grid.width(DiagramMetrics.borderWidth)
        let radius = grid.corner(DiagramMetrics.cornerRadius)
        let bottom = grid.edge(y: card.frame.minY + card.headerHeight)
        let header = card.isRoot ? palette.rootHeader : palette.header(ofGroup: card.group)

        let borderColor = card.isRoot ? palette.rootHeader : palette.border
        let fillColor = closeness == .names ? header : palette.card
        if radius == 0 {
            context.setFillColor(borderColor.cgColor)
            fill([frame])
            context.setFillColor(fillColor.cgColor)
            fill([frame.insetBy(dx: width, dy: width)])
        } else {
            context.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.setFillColor(fillColor.cgColor)
            context.fillPath()
        }

        if closeness != .names {
            fillTop(of: frame, height: bottom - frame.minY, header)
            if !card.isRoot {
                context.setFillColor(palette.border.cgColor)
                fill([CGRect(x: frame.minX, y: bottom - width, width: frame.width, height: width)])
            }
        }
        if let group = card.group {
            let height = max(grid.width(DiagramMetrics.groupBandHeight), closeness == .names ? 3 / zoom : 0)
            fillTop(of: frame, height: height, palette.groups[group % palette.groups.count])
        }

        if radius > 0 {
            let border = frame.insetBy(dx: width / 2, dy: width / 2)
            let borderRadius = min(radius - width / 2, border.width / 2, border.height / 2)
            context.addPath(CGPath(roundedRect: border, cornerWidth: borderRadius, cornerHeight: borderRadius, transform: nil))
            context.setLineWidth(width)
            context.setStrokeColor(borderColor.cgColor)
            context.strokePath()
        }

        guard closeness != .names else { return }
        writeHeader(of: card, &ink)
        for row in card.rows where row.name.middle + 11 > clip.minY && row.name.middle - 11 < clip.maxY { draw(row, &ink) }
        guard let footnote = card.footnote else { return }
        if closeness == .everything { write(footnote, palette.secondaryText, &ink) } else { addBar(for: footnote, &ink) }
    }

    /// Fills the upper part of a card, whose corners are round. A clip would
    /// do the same and takes several times as long.
    private func fillTop(of frame: CGRect, height: CGFloat, _ color: DiagramColor) {
        let radius = grid.corner(DiagramMetrics.cornerRadius)
        guard radius > 0 else {
            context.setFillColor(color.cgColor)
            return fill([CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: height)])
        }
        // Where the round corner is at the lower edge of the part.
        let drop = max(radius - height, 0)
        let inset = radius - (radius * radius - drop * drop).squareRoot()
        let angle = asin(drop / radius)
        let (y, bottom) = (frame.minY + radius, frame.minY + height)
        context.beginPath()
        context.move(to: CGPoint(x: frame.minX + inset, y: bottom))
        context.addArc(
            center: CGPoint(x: frame.minX + radius, y: y), radius: radius, startAngle: .pi + angle, endAngle: 1.5 * .pi, clockwise: false
        )
        context.addArc(
            center: CGPoint(x: frame.maxX - radius, y: y), radius: radius, startAngle: 1.5 * .pi, endAngle: 2 * .pi - angle, clockwise: false
        )
        context.addLine(to: CGPoint(x: frame.maxX - inset, y: bottom))
        context.closePath()
        context.setFillColor(color.cgColor)
        context.fillPath()
    }

    private func writeHeader(of card: DiagramScene.Card, _ ink: inout Ink) {
        let nameColor = card.isRoot ? palette.rootText : palette.text
        guard closeness == .keys else {
            write(card.name, nameColor, &ink)
            if let schema = card.schema { write(schema, card.isRoot ? palette.rootSecondaryText : palette.text, &ink) }
            return
        }
        // The names are what is left to read, so they take the room there is.
        let largest: CGFloat = card.schema == nil ? 1.5 : 1.25
        write(card.name, nameColor, scale: scale(of: card.name, upTo: largest), &ink)
        if let schema = card.schema {
            write(schema, card.isRoot ? palette.rootSecondaryText : palette.text, scale: scale(of: schema, upTo: largest), &ink)
        }
    }

    /// How much larger a text can be drawn in its room.
    private func scale(of text: DiagramScene.Text, upTo largest: CGFloat) -> CGFloat {
        max(1, min(largest, text.width / max(texts[text].width, 1)))
    }

    private func draw(_ row: DiagramScene.Row, _ ink: inout Ink) {
        if closeness == .keys, !row.isListedForKey { return addBar(for: row.name, &ink) }
        // Without the types there is more room for the names.
        write(row.name, palette.text, scale: closeness == .keys ? min(1.25, row.room / texts[row.name].width) : 1, &ink)
        if closeness == .everything { write(row.type, palette.secondaryText, &ink) }
        guard let symbol = row.symbol else { return }
        let place = grid.middle(CGPoint(x: row.name.x - CGFloat(CardShape.symbolWidth), y: row.name.middle), width: 0)
        switch symbol {
        case .primary: drawKey(at: place)
        case .foreign:
            KeySymbols.addArrow(to: context, at: place)
            strokeSymbol()
        case .primaryAndForeign:
            drawKey(at: CGPoint(x: place.x, y: place.y - 2), teethUp: true)
            KeySymbols.addSmallArrow(to: context, at: place)
            strokeSymbol()
        }
    }

    /// Stands for a text that is too small to read.
    private func addBar(for text: DiagramScene.Text, _ ink: inout Ink) {
        ink.bars.append(grid.rect(CGRect(x: text.x, y: text.middle - 3, width: min(text.width, texts[text].width), height: 6)))
    }

    private func drawKey(at place: CGPoint, teethUp: Bool = false) {
        KeySymbols.addKey(to: context, at: place, teethUp: teethUp)
        context.setFillColor(palette.key.cgColor)
        context.fillPath()
    }

    private func strokeSymbol() {
        context.setLineWidth(1.25)
        context.setStrokeColor(palette.secondaryText.cgColor)
        context.strokePath()
    }

    // MARK: Text

    private func write(_ text: DiagramScene.Text, _ color: DiagramColor, scale: CGFloat = 1, _ ink: inout Ink) {
        let baseline = text.middle + texts.capHeight(of: text.role) * scale / 2
        if isPage, text.string.contains("_") {
            drawOutlines(of: text, color, baseline: baseline, scale: scale)
        } else {
            ink.add(texts[text], color, x: text.x, baseline: baseline, scale: scale)
        }
    }

    /// PDFKit, and with it Preview, takes the underscore of the system font
    /// for a line of its own and reads `order_items` as three words, so that a
    /// search does not find it. Helvetica does not have this problem. The name
    /// is therefore drawn as shapes, under the same text in Helvetica that is
    /// not visible, as scanned pages have it. Seen with macOS 27.
    private func drawOutlines(of text: DiagramScene.Text, _ color: DiagramColor, baseline: CGFloat, scale: CGFloat) {
        let shaped = texts[text]
        for run in shaped.runs {
            for (glyph, position) in zip(run.glyphs, run.positions) {
                var place = CGAffineTransform(
                    a: scale, b: 0, c: 0, d: -scale, tx: text.x + position.x * scale, ty: baseline - position.y * scale
                )
                // Nil for a space.
                if let shape = CTFontCreatePathForGlyph(run.font, glyph, &place) { context.addPath(shape) }
            }
        }
        context.setFillColor(color.cgColor)
        context.fillPath()

        let font = CTFontCreateWithName("Helvetica" as CFString, texts.fontSize(of: text.role), nil)
        let attributes = [kCTFontAttributeName: font] as CFDictionary
        guard let string = CFAttributedStringCreate(nil, text.string as CFString, attributes) else { return }
        let line = CTLineCreateWithAttributedString(string)
        let stretch = shaped.width * scale / max(CTLineGetTypographicBounds(line, nil, nil, nil), 1)
        context.setTextDrawingMode(.invisible)
        context.textMatrix = CGAffineTransform(scaleX: stretch, y: -scale)
        context.textPosition = CGPoint(x: text.x, y: baseline)
        CTLineDraw(line, context)
        context.setTextDrawingMode(.fill)
    }

    /// Only the names of the tables, as large as they have to be to be read.
    private func drawNames() {
        // Of all cards and not of those in the clip, or the choice would
        // change with what is scrolled into view.
        let labels = NameLabel.labels(of: scene, zoom: zoom, texts: texts).filter { $0.label.frame.intersects(clip) }
        // A ring of copies in the colour of the canvas keeps a name apart from
        // the lines it covers. Glyphs come out of a cache, and an outline
        // around each one would be computed for every frame.
        var halo = Ink()
        for (_, label) in labels where !label.fits {
            for step in 0..<8 {
                let angle = CGFloat(step) * .pi / 4
                add(label, palette.canvas, offset: CGVector(dx: 2 * cos(angle) / zoom, dy: 2 * sin(angle) / zoom), &halo)
            }
        }
        halo.draw(in: context, grid)
        var ink = Ink()
        for (index, label) in labels {
            add(label, scene.cards[index].isRoot && label.fits ? palette.rootText : palette.text, offset: .zero, &ink)
        }
        ink.draw(in: context, grid)
    }

    private func add(_ label: NameLabel, _ color: DiagramColor, offset: CGVector, _ ink: inout Ink) {
        for line in label.lines {
            ink.add(line.text, color, x: line.x + offset.dx, baseline: line.baseline + offset.dy, scale: label.scale)
        }
    }
}

/// Collects the texts of a pass and the bars in place of texts, to draw all of
/// one font and colour at once.
private struct Ink {
    private struct Batch {
        let font: CTFont
        let color: DiagramColor
        let scale: CGFloat
        var glyphs: [CGGlyph] = []
        var positions: [CGPoint] = []

        func isFor(_ other: CTFont, _ otherColor: DiagramColor, _ otherScale: CGFloat) -> Bool {
            guard color == otherColor, scale == otherScale else { return false }
            return font === other || CFEqual(font, other)
        }
    }

    private var batches: [Batch] = []
    var bars: [CGRect] = []

    mutating func add(_ text: ShapedText, _ color: DiagramColor, x: CGFloat, baseline: CGFloat, scale: CGFloat) {
        for run in text.runs {
            let index = batches.firstIndex { $0.isFor(run.font, color, scale) } ?? {
                batches.append(Batch(font: run.font, color: color, scale: scale))
                return batches.count - 1
            }()
            batches[index].glyphs += run.glyphs
            batches[index].positions += run.positions.map { CGPoint(x: x + $0.x * scale, y: baseline - $0.y * scale) }
        }
    }

    func draw(in context: CGContext, _ grid: PixelGrid) {
        context.setTextDrawingMode(.fill)
        for batch in batches {
            context.setFillColor(batch.color.cgColor)
            context.textMatrix = CGAffineTransform(scaleX: batch.scale, y: -batch.scale)
            context.textPosition = .zero
            let positions = batch.positions.map { CGPoint(x: $0.x / batch.scale, y: -grid.edge(y: $0.y) / batch.scale) }
            CTFontDrawGlyphs(batch.font, batch.glyphs, positions, batch.glyphs.count, context)
        }
    }
}
