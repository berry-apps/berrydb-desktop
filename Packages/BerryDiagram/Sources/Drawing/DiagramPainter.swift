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
    ///   - aids: nil for a picture, which has nothing to click either.
    public func draw(
        _ scene: DiagramScene, in context: CGContext, palette: DiagramPalette, zoom: CGFloat, isPage: Bool = false,
        aids: DiagramAids? = nil
    ) {
        context.saveGState()
        defer { context.restoreGState() }
        Drawing(
            scene: scene, context: context, palette: palette, zoom: zoom, texts: texts,
            grid: PixelGrid(context, isOn: !isPage), clip: context.boundingBoxOfClipPath, isPage: isPage,
            aids: aids, highlight: Highlight(aids, in: scene)
        ).draw()
    }

    /// The scene as an SVG with `margin` around it.
    func svg(of scene: DiagramScene, palette: DiagramPalette, margin: CGFloat) -> String {
        let surface = SVGSurface()
        let area = CGRect(origin: .zero, size: scene.size).insetBy(dx: -margin, dy: -margin)
        Drawing(
            scene: scene, context: surface, palette: palette, zoom: 1, texts: texts, grid: PixelGrid(nil, isOn: false), clip: area,
            isPage: true, aids: nil, highlight: Highlight(nil, in: scene)
        ).draw()
        return surface.document(of: area)
    }
}

/// What the aids mean for the parts of a scene.
private struct Highlight {
    let lines: [DiagramScene.Trunk]
    var rows: [DiagramNodeID: Set<Int>] = [:]
    /// The cards that belong to the selection. Nil without one.
    let chosen: Set<DiagramNodeID>?
    let selectedCard: DiagramNodeID?

    init(_ aids: DiagramAids?, in scene: DiagramScene) {
        let selected = aids?.selected.map(scene.keys) ?? []
        let links = Set(selected + (aids?.pointed.map(scene.keys) ?? [])).compactMap { scene.links[$0] }
        lines = links.compactMap(\.line)
        for link in links { rows.merge(link.rows) { $0.union($1) } }
        selectedCard = if case .table(let id)? = aids?.selected { id } else { nil }
        chosen = switch aids?.selected {
        case .table?, .keys?: aids?.selected.map(scene.tables)
        case .note?, .area?, nil: nil
        }
    }
}

/// One pass over a scene.
private struct Drawing<Surface: DrawingSurface> {
    let scene: DiagramScene
    let context: Surface
    var palette: DiagramPalette
    let zoom: CGFloat
    let texts: ShapedTexts
    let grid: PixelGrid
    let clip: CGRect
    let isPage: Bool
    let aids: DiagramAids?
    let highlight: Highlight
    private let outlines = PageOutlines()

    private var closeness: DiagramCloseness { DiagramCloseness(zoom: zoom) }

    func draw() {
        context.setFillColor(palette.canvas.cgColor)
        context.fill([clip])
        // Of all cards and not of those in the clip, or the choice would
        // change with what is scrolled into view.
        let names = closeness == .names ? NameLabel.labels(of: scene, zoom: zoom, texts: texts) : []
        defer {
            drawBadges()
            drawNotes()
        }
        drawAreas()
        guard let chosen = highlight.chosen else {
            draw(scene.trunks, palette.line, width: DiagramMetrics.lineWidth)
            drawHighlightedLines()
            return drawCards(Array(scene.cards.indices), names)
        }
        var rest = self
        rest.palette = palette.faint
        rest.draw(scene.trunks, rest.palette.line, width: DiagramMetrics.lineWidth)
        rest.drawCards(scene.cards.indices.filter { !chosen.contains(scene.cards[$0].id) }, names)
        drawHighlightedLines()
        drawCards(scene.cards.indices.filter { chosen.contains(scene.cards[$0].id) }, names, withTitle: false)
    }

    private func drawHighlightedLines() {
        draw(highlight.lines, palette.accent, width: DiagramMetrics.litLineWidth)
    }

    // MARK: Areas and notes

    /// A selection leaves them as they are: they say where a table belongs.
    private func drawAreas() {
        var ink = Ink()
        for area in scene.areas where area.frame.intersects(clip) {
            let color = palette.groups[area.color % palette.groups.count]
            box(area.frame, radius: 10, palette.area(area.color), color, isSelected: aids?.selected == .area(area.id))
            // As large as the room allows from far away.
            write(area.title, palette.text, scale: scale(of: area.title, upTo: max(1, min(0.7 / zoom, 4))), &ink)
        }
        ink.draw(in: context, grid)
        // From each note to the table it is about, below the cards.
        context.beginPath()
        for note in scene.notes {
            guard let table = note.table else { continue }
            context.move(to: CGPoint(x: note.frame.midX, y: note.frame.midY))
            context.addLine(to: table)
        }
        context.setLineWidth(grid.width(DiagramMetrics.borderWidth))
        context.setStrokeColor(palette.border.cgColor)
        context.drawPath(using: .stroke)
    }

    private func drawNotes() {
        var (ink, underlines) = (Ink(), [CGRect]())
        for note in scene.notes where note.frame.intersects(clip) {
            box(note.frame, radius: 4, palette.note, palette.border, isSelected: aids?.selected == .note(note.id))
            guard closeness != .names else { continue }
            for piece in note.pieces {
                guard closeness == .everything else {
                    addBar(for: piece.text, &ink)
                    continue
                }
                write(piece.text, palette.text, &ink)
                let text = piece.text
                if piece.link != nil { underlines.append(CGRect(x: text.x, y: text.middle + 7, width: text.width, height: 1)) }
            }
        }
        context.setFillColor(palette.bar.cgColor)
        fill(ink.bars)
        context.setFillColor(palette.text.cgColor)
        fill(underlines.map(grid.rect))
        ink.draw(in: context, grid)
    }

    /// Above the cards and the lines, and as bright beside a selection: a plan
    /// is carried out whatever is selected.
    private func drawBadges() {
        let isFar = closeness == .names
        // As large on the screen from far away as it is from near.
        let radius = DiagramScene.Badge.diameter / 2 * (isFar ? 1 / zoom : 1)
        let near = clip.insetBy(dx: -1.5 * radius, dy: -1.5 * radius)
        for badge in scene.badges {
            guard let place = isFar ? badge.corner : badge.place, near.contains(place) else { continue }
            draw(badge.mark, at: place, radius: radius)
        }
    }

    func draw(_ mark: DiagramMark, at place: CGPoint, radius: CGFloat = DiagramScene.Badge.diameter / 2) {
        MarkSymbols.draw(mark, on: context, at: place, radius: radius, palette: palette)
    }

    private func box(_ frame: CGRect, radius: CGFloat, _ ground: DiagramColor, _ border: DiagramColor, isSelected: Bool) {
        let width = grid.width(isSelected ? DiagramMetrics.litLineWidth : DiagramMetrics.borderWidth), radius = grid.corner(radius)
        let place = grid.rect(frame).insetBy(dx: width / 2, dy: width / 2)
        context.addPath(CGPath(roundedRect: place, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.setFillColor(ground.cgColor)
        context.setStrokeColor((isSelected ? palette.accent : border).cgColor)
        context.setLineWidth(width)
        context.drawPath(using: .fillStroke)
    }

    private func drawCards(_ cards: [Int], _ names: [(card: Int, label: NameLabel)], withTitle: Bool = true) {
        var ink = Ink()
        let near = clip.insetBy(dx: -DiagramScene.OpenEnd.width, dy: aids?.found.isEmpty == false || aids?.chosen.isEmpty == false ? -4 / zoom : 0)
        for index in cards where scene.cards[index].frame.intersects(near) { draw(scene.cards[index], &ink) }
        if withTitle, let title = scene.gridTitle, closeness != .names { write(title, palette.secondaryText, &ink) }
        if withTitle, let caption = scene.caption { write(caption, palette.text, &ink) }
        context.setFillColor(palette.bar.cgColor)
        fill(ink.bars)
        ink.draw(in: context, grid)
        let shown = Set(cards)
        drawNames(names.filter { shown.contains($0.card) && $0.label.frame.intersects(clip) })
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

    private func draw(_ trunks: [DiagramScene.Trunk], _ color: DiagramColor, width: CGFloat) {
        let width = grid.width(width)
        let color = color.cgColor
        context.setLineWidth(width)
        context.setStrokeColor(color)
        context.setFillColor(color)
        let showsMarks = closeness != .names
        var lines = Lines(), confirmations: [CGPoint] = []
        for trunk in trunks where trunk.bounds.insetBy(dx: -10, dy: -10).intersects(clip) {
            context.beginPath()
            // Not shorter than can be seen from far away.
            let strokes = trunk.isDashed ? trunk.strokes.flatMap { $0.dashes(of: max(DiagramMetrics.dashLength, 4 / zoom)) } : trunk.strokes
            for stroke in strokes { add(stroke, width, showsMarks: showsMarks, &lines) }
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
            confirmations += trunk.confirmations.filter(isNearClip)
            for junction in trunk.junctions where isNearClip(junction) {
                let (middle, radius) = (grid.middle(junction, width: width), DiagramMetrics.junctionRadius)
                context.addEllipse(in: CGRect(x: middle.x - radius, y: middle.y - radius, width: 2 * radius, height: 2 * radius))
                context.fillPath()
            }
        }
        fill(lines.straight)
        context.addPath(lines.bends)
        context.fillPath()
        // Over the lines, which are only filled now.
        for place in confirmations { drawConfirmation(at: grid.middle(place, width: width)) }
    }

    /// A circle with a check mark, in the colour of the line.
    private func drawConfirmation(at place: CGPoint) {
        let radius = DiagramMetrics.confirmationRadius
        context.setFillColor(palette.canvas.cgColor)
        context.beginPath()
        context.addEllipse(in: CGRect(x: place.x - radius, y: place.y - radius, width: 2 * radius, height: 2 * radius))
        context.drawPath(using: .fillStroke)
        context.beginPath()
        context.move(to: CGPoint(x: place.x - 2.5, y: place.y + 0.3))
        context.addLine(to: CGPoint(x: place.x - 0.7, y: place.y + 2.2))
        context.addLine(to: CGPoint(x: place.x + 2.7, y: place.y - 2))
        context.strokePath()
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
        let isSelected = card.id == highlight.selectedCard
        let width = grid.width(isSelected ? DiagramMetrics.selectedBorderWidth : DiagramMetrics.borderWidth)
        let radius = grid.corner(DiagramMetrics.cornerRadius)
        let bottom = grid.edge(y: card.frame.minY + card.headerHeight)
        let header = card.isRoot ? palette.rootHeader : palette.header(ofGroup: card.group)

        let borderColor = isSelected ? palette.accent : card.isRoot ? palette.rootHeader : palette.border
        // The card of a group has nothing below its header.
        let isHeader = closeness == .names || card.frame.height <= card.headerHeight
        let fillColor = isHeader ? header : palette.card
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

        if !isHeader {
            fillTop(of: frame, height: bottom - frame.minY, header)
            if !card.isRoot {
                context.setFillColor(palette.border.cgColor)
                let height = grid.width(DiagramMetrics.borderWidth)
                fill([CGRect(x: frame.minX, y: bottom - height, width: frame.width, height: height)])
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

        let found = aids?.found[card.id]
        if found != nil { ring(frame, palette.found) }
        if aids?.chosen.contains(card.id) == true { ring(frame, palette.accent) }
        guard closeness != .names else { return }
        for row in card.rows where found?.contains(row.name.string) == true { light(row, of: card, palette.foundRow, palette.found) }
        for row in highlight.rows[card.id] ?? [] { light(card.rows[row], of: card, palette.litRow, palette.accent) }
        writeHeader(of: card, &ink)
        for row in card.rows where row.name.middle + 11 > clip.minY && row.name.middle - 11 < clip.maxY { draw(row, &ink) }
        // There is nothing to click on a picture.
        for end in card.openEnds where aids != nil {
            KeySymbols.addPlus(to: context, at: grid.middle(CGPoint(x: card.frame.minX, y: end.middle), width: 0))
            strokeSymbol()
        }
        // A picture says how many columns are left out, and not how to fold.
        guard let footnote = card.footnote, aids != nil || card.columnsToggle != .fewer else { return }
        guard closeness == .everything else { return addBar(for: footnote, &ink) }
        write(footnote, palette.secondaryText, &ink)
        guard aids != nil, let toggle = card.columnsToggle else { return }
        let place = grid.middle(CGPoint(x: footnote.x + footnote.width, y: footnote.middle), width: 0)
        KeySymbols.addChevron(to: context, at: place, up: toggle == .fewer)
        strokeSymbol()
    }

    /// Marks a card at every zoom: outside its border, where a selected card
    /// has none.
    private func ring(_ frame: CGRect, _ color: DiagramColor) {
        let width = grid.width(max(2, 2 / zoom))
        let place = frame.insetBy(dx: -1.5 * width, dy: -1.5 * width)
        let radius = grid.corner(DiagramMetrics.cornerRadius) + 1.5 * width
        context.addPath(CGPath(roundedRect: place, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.setLineWidth(width)
        context.setStrokeColor(color.cgColor)
        context.strokePath()
    }

    /// Marks a row by a ground with an outline, which shows without the colour.
    private func light(_ row: DiagramScene.Row, of card: DiagramScene.Card, _ ground: DiagramColor, _ outline: DiagramColor) {
        let place = grid.rect(card.frame(ofLineAt: row.name.middle).insetBy(dx: 4, dy: 1.5))
        let width = grid.width(DiagramMetrics.borderWidth)
        context.addPath(CGPath(roundedRect: place.insetBy(dx: width / 2, dy: width / 2), cornerWidth: 4, cornerHeight: 4, transform: nil))
        context.setFillColor(ground.cgColor)
        context.setStrokeColor(outline.cgColor)
        context.setLineWidth(width)
        context.drawPath(using: .fillStroke)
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
        drawSymbol(of: row)
    }

    func drawSymbol(of row: DiagramScene.Row) {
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

    /// The end of a line at the side of a card.
    func drawLineEnd(_ line: DiagramScene.Trunk) {
        draw([line], palette.line, width: DiagramMetrics.lineWidth)
        guard let mark = line.marks.first else { return }
        context.setFillColor(palette.line.cgColor)
        fill([grid.rect(CGRect(x: mark.point.x - 1, y: 0, width: 1, height: scene.size.height))])
    }

    private func drawKey(at place: CGPoint, teethUp: Bool = false) {
        KeySymbols.addKey(to: context, at: place, teethUp: teethUp)
        context.setFillColor(palette.key.cgColor)
        context.fillPath()
    }

    func strokeSymbol() {
        context.setLineWidth(1.25)
        context.setStrokeColor(palette.secondaryText.cgColor)
        context.strokePath()
    }

    // MARK: Text

    private func write(_ text: DiagramScene.Text, _ color: DiagramColor, scale: CGFloat = 1, _ ink: inout Ink) {
        let baseline = text.middle + texts.capHeight(of: text.role) * scale / 2
        guard let glyphs = context.glyphs else {
            return context.write(.init(
                shown: texts.shown(text), whole: text.string, role: text.role, fontSize: texts.fontSize(of: text.role) * scale,
                color: color, origin: CGPoint(x: text.x, y: baseline), width: texts[text].width * scale
            ))
        }
        if isPage, text.string.contains("_") || texts[text].runs.count > 1 {
            drawOutlines(of: text, color, baseline: baseline, scale: scale, in: glyphs)
        } else {
            ink.add(texts[text], color, x: text.x, baseline: baseline, scale: scale)
        }
    }

    /// PDFKit, and with it Preview, takes the underscore of the system font
    /// for a line of its own and reads `order_items` as three words, so that a
    /// search does not find it. Helvetica does not have this problem. The name
    /// is therefore drawn as shapes, under the same text in Helvetica that is
    /// not visible, as scanned pages have it. The same helps a name in more
    /// than one font, such as `注文1`, which is read as two words. Seen with
    /// macOS 27.
    private func drawOutlines(of text: DiagramScene.Text, _ color: DiagramColor, baseline: CGFloat, scale: CGFloat, in context: CGContext) {
        let shaped = texts[text]
        for run in shaped.runs {
            // An emoji is a picture and has no outline.
            if CTFontGetSymbolicTraits(run.font).contains(.traitColorGlyphs) {
                context.textMatrix = CGAffineTransform(scaleX: scale, y: -scale)
                context.textPosition = .zero
                let places = run.positions.map { CGPoint(x: text.x / scale + $0.x, y: $0.y - baseline / scale) }
                CTFontDrawGlyphs(run.font, run.glyphs, places, places.count, context)
                continue
            }
            for (glyph, position) in zip(run.glyphs, run.positions) {
                let place = CGAffineTransform(
                    a: scale, b: 0, c: 0, d: -scale, tx: text.x + position.x * scale, ty: baseline - position.y * scale
                )
                outlines.draw(glyph, of: run.font, color, at: place, in: context)
            }
        }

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
    private func drawNames(_ labels: [(card: Int, label: NameLabel)]) {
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

/// The outlines on one page. The file has each of them once, however often it
/// is drawn, or a diagram of 200 tables would be too large for an email.
private final class PageOutlines {
    private struct Key: Hashable {
        let font: CTFont
        let glyph: CGGlyph
        let color: DiagramColor
    }

    /// Nil for a space.
    private var made: [Key: (shape: CGLayer, origin: CGPoint)?] = [:]

    func draw(_ glyph: CGGlyph, of font: CTFont, _ color: DiagramColor, at place: CGAffineTransform, in context: CGContext) {
        let key = Key(font: font, glyph: glyph, color: color)
        let known: (shape: CGLayer, origin: CGPoint)? = made[key] ?? Self.outline(key, for: context)
        made[key] = .some(known)
        guard let (shape, origin) = known else { return }
        context.saveGState()
        context.concatenate(place)
        context.draw(shape, at: origin)
        context.restoreGState()
    }

    private static func outline(_ key: Key, for context: CGContext) -> (shape: CGLayer, origin: CGPoint)? {
        guard let path = CTFontCreatePathForGlyph(key.font, key.glyph, nil), !path.isEmpty else { return nil }
        let area = path.boundingBoxOfPath
        guard let layer = CGLayer(context, size: area.size, auxiliaryInfo: nil), let inner = layer.context else { return nil }
        inner.translateBy(x: -area.minX, y: -area.minY)
        inner.addPath(path)
        inner.setFillColor(key.color.cgColor)
        inner.fillPath()
        return (layer, area.origin)
    }
}

// MARK: - Legend

/// What a legend explains.
public enum DiagramSymbol: CaseIterable, Sendable {
    case primaryKey, foreignKey, primaryAndForeignKey, exactlyOne, zeroOrOne, zeroOrMany, notEnforced, likely, confirmed, missingTable
    /// What is planned and not carried out.
    case added, changed, removed
}

extension DiagramPainter {
    public static let symbolSize = CGSize(width: 48, height: 16)

    /// Draws a symbol as it is on the diagrams, with the edge of a card at the
    /// left where it is the end of a line.
    public func draw(_ symbol: DiagramSymbol, in context: CGContext, palette: DiagramPalette) {
        let middle = Self.symbolSize.height / 2
        func row(_ key: DiagramScene.KeySymbol) -> DiagramScene.Row {
            let text = DiagramScene.Text(string: "", role: .columnName, x: 16 + CGFloat(CardShape.symbolWidth), width: 0, middle: middle)
            return .init(name: text, type: text, symbol: key, isListedForKey: true)
        }
        func line(_ kind: DiagramScene.Mark.Kind?, strikes: [CGPoint] = [], isDashed: Bool = false, confirmations: [CGPoint] = []) -> DiagramScene.Trunk {
            let marks = kind.map {
                [DiagramScene.Mark(kind: $0, point: CGPoint(x: 6, y: middle), direction: 1, reach: DiagramMetrics.barLength / 2, isOnBranches: false)]
            } ?? []
            let points = [CGPoint(x: kind == nil ? 0 : 6, y: middle), CGPoint(x: Self.symbolSize.width, y: middle)]
            return .init(
                bounds: CGRect(origin: .zero, size: Self.symbolSize),
                strokes: [.init(points: points, startInset: marks.first?.length ?? 0)], junctions: [], marks: marks, strikes: strikes,
                isDashed: isDashed, confirmations: confirmations
            )
        }
        let scene = DiagramScene(size: Self.symbolSize, cards: [], trunks: [], links: [:], cardsByImportance: [], gridTitle: nil)
        let drawing = Drawing(
            scene: scene, context: context, palette: palette, zoom: 1, texts: texts, grid: PixelGrid(context, isOn: true),
            clip: CGRect(origin: .zero, size: Self.symbolSize), isPage: false, aids: nil, highlight: Highlight(nil, in: scene)
        )
        switch symbol {
        case .primaryKey: drawing.drawSymbol(of: row(.primary))
        case .foreignKey: drawing.drawSymbol(of: row(.foreign))
        case .primaryAndForeignKey: drawing.drawSymbol(of: row(.primaryAndForeign))
        case .exactlyOne: drawing.drawLineEnd(line(.parent(.exactlyOne)))
        case .zeroOrOne: drawing.drawLineEnd(line(.parent(.zeroOrOne)))
        case .zeroOrMany: drawing.drawLineEnd(line(.child(.zeroOrMany)))
        case .notEnforced: drawing.drawLineEnd(line(nil, strikes: [CGPoint(x: Self.symbolSize.width / 2, y: middle)]))
        case .likely: drawing.drawLineEnd(line(nil, isDashed: true))
        case .confirmed: drawing.drawLineEnd(line(nil, isDashed: true, confirmations: [CGPoint(x: Self.symbolSize.width / 2, y: middle)]))
        case .missingTable:
            KeySymbols.addPlus(to: context, at: CGPoint(x: 31, y: middle))
            drawing.strokeSymbol()
        case .added: drawing.draw(.added, at: CGPoint(x: 22, y: middle))
        case .changed: drawing.draw(.changed, at: CGPoint(x: 22, y: middle))
        case .removed: drawing.draw(.removed, at: CGPoint(x: 22, y: middle))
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

    func draw(in surface: some DrawingSurface, _ grid: PixelGrid) {
        guard let context = surface.glyphs else { return }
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
