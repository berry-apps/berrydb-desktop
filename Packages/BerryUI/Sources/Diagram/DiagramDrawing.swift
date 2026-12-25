import AppKit
import BerryDiagram
import BerryDriverKit

extension DiagramFonts {
    static let app = DiagramFonts { role in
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
}

/// A diagram that is laid out and ready to be drawn.
struct DiagramDrawing: Sendable, Identifiable {
    /// Keeps the text it has shaped, so every diagram draws with the one.
    static let painter = DiagramPainter(fonts: .app)
    /// How long to look for a better layout before the diagram is shown.
    private static let timeLimit = Duration.seconds(1)

    let id = UUID()
    let scene: DiagramScene
    /// What is drawn, for what is said about it.
    let model: DiagramModel
    /// The cards with their places, sorted by id.
    let cards: [DiagramLayoutResult.Card]
    let root: DiagramNodeID?
    /// The part with lines, above the grid of tables without one.
    let connectedSize: CGSize
    /// Whether it takes the place of one that shows about the same.
    let isReloaded: Bool
    /// The card that a person changed, or added tables to, to make this one
    /// of the one before. It stays where it is on the screen.
    let anchor: DiagramNodeID?
    /// What is selected and shown when it appears.
    let focus: DiagramTarget?
    /// A column of the table in `focus` to scroll to.
    var focusedColumn: String?
    let omittedTables: [TableRef]
    let likely: DiagramLikelyCheck?
    private let order: DiagramOrder

    /// Lays out what was read. Not for the main thread. Throws only when the
    /// task is cancelled.
    /// - Parameters:
    ///   - expanded: the tables whose cards list every column.
    ///   - earlier: the diagram that this one takes the place of. The tables
    ///     that are on both stay about where they are.
    init(
        _ reading: DiagramReading, expanded: Set<DiagramNodeID> = [], after earlier: DiagramDrawing? = nil,
        anchor: DiagramNodeID? = nil, focus: DiagramTarget? = nil, bundle: Bundle = berryModuleBundle
    ) throws {
        var model = reading.model
        if let more = Self.cardForOmittedTables(of: reading, bundle: bundle) { model.tables.append(more) }
        let layout = try DiagramLayout.arrange(
            model, options: .init(
                content: CardContent(root: reading.root, expanded: expanded), timeLimit: Self.timeLimit, order: earlier?.order
            ),
            measuring: DiagramFonts.app
        )
        scene = DiagramScene(
            layout, of: model, root: reading.root, labels: DiagramText.labels(for: reading, bundle: bundle), measuring: DiagramFonts.app
        )
        self.model = model
        cards = layout.cards
        root = reading.root
        let grid = layout.unrelatedFrame.flatMap { $0.minY > 0 ? $0.minY : nil }
        connectedSize = CGSize(width: layout.size.width, height: grid ?? layout.size.height)
        isReloaded = earlier != nil
        self.anchor = anchor
        self.focus = focus
        omittedTables = reading.omittedTables
        likely = reading.likely
        order = layout.order
    }

    static let omittedCard = DiagramNodeID(rawValue: "\u{1F}omitted tables")

    /// Stands on the diagram, so that a copied picture does not look complete
    /// either. It has the schema of the root, or it would count as a second
    /// one and every card would name its schema.
    private static func cardForOmittedTables(of reading: DiagramReading, bundle: Bundle) -> DiagramTable? {
        guard reading.omittedTableCount > 0, let root = reading.model.tables.first(where: { $0.id == reading.root }) else { return nil }
        return DiagramTable(
            id: omittedCard,
            ref: .init(database: root.ref.database, name: DiagramText.moreTables(reading.omittedTableCount, bundle: bundle)),
            state: .loaded
        )
    }

    /// All of it, on white.
    var picture: DiagramPicture {
        let scene = model.guesses.isEmpty ? scene : scene.captioned(L("Dashed lines: likely relationships that no foreign key declares"), measuring: DiagramFonts.app)
        return DiagramPicture(scene, painter: Self.painter)
    }

    func frame(of table: DiagramNodeID) -> CGRect? { cards.first { $0.id == table }?.frame }
    var rootFrame: CGRect? { root.flatMap { frame(of: $0) } }

    /// Where a person starts: the table the diagram was opened from. Of a
    /// schema, the one that most keys refer to.
    var start: DiagramNodeID? {
        let counts = model.lines.reduce(into: [DiagramNodeID: Int]()) { $0[$1.parent, default: 0] += 1 }
        return root ?? tablesInOrder.max { counts[$0, default: 0] < counts[$1, default: 0] }
    }

    /// What a click selects.
    func target(at point: CGPoint, zoom: CGFloat) -> DiagramTarget? {
        let target = scene.target(at: point, zoom: zoom)
        return target == .table(Self.omittedCard) ? nil : target
    }

    func contains(_ target: DiagramTarget) -> Bool {
        switch target {
        case .table(let id): frame(of: id) != nil
        case .keys(let ids): Set(ids).isSubset(of: model.lines.map(\.id))
        }
    }

    /// What to show of this diagram in place of `viewport` on `earlier`: the
    /// table nearest the middle of the window stays where it is.
    func viewport(_ viewport: DiagramViewport, after earlier: DiagramDrawing) -> DiagramViewport {
        func distance(_ frame: CGRect) -> CGFloat {
            let (x, y) = (viewport.center.x, viewport.center.y)
            return hypot(max(frame.minX - x, 0, x - frame.maxX), max(frame.minY - y, 0, y - frame.maxY))
        }
        let places = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.frame) })
        let kept = earlier.cards.filter { places[$0.id] != nil }
        guard let nearest = kept.min(by: { distance($0.frame) < distance($1.frame) }), let place = places[nearest.id] else {
            return viewport
        }
        var moved = viewport
        moved.center.x += place.minX - nearest.frame.minX
        moved.center.y += place.minY - nearest.frame.minY
        return moved
    }
}

/// Which part of a diagram a window shows.
struct DiagramViewport: Equatable {
    static let zooms: ClosedRange<CGFloat> = 0.1...3
    /// Below this zoom, the diagram of a table opens larger than it fits.
    private static let leastFit: CGFloat = 0.65
    private static let largerThanFit: CGFloat = 0.75

    var zoom: CGFloat
    /// The point of the scene in the middle of the window.
    var center: CGPoint

    /// How much of the canvas is left free around the scene, in points of the
    /// scene. Below 35 percent only the tables' names are drawn, in one size
    /// on the screen, and those at the edge reach past their cards.
    static func margin(at zoom: CGFloat) -> CGFloat {
        zoom < DiagramScene.namesOnlyZoom ? max(48 / zoom, DiagramPicture.margin) : DiagramPicture.margin
    }

    /// All of the scene, and never larger than its real size.
    static func fitting(_ scene: CGSize, in window: CGSize) -> DiagramViewport {
        func zoom(margin: CGFloat, on screen: CGFloat) -> CGFloat {
            min(
                (window.width - screen) / (scene.width + 2 * margin), (window.height - screen) / (scene.height + 2 * margin)
            )
        }
        var fit = zoom(margin: DiagramPicture.margin, on: 0)
        if fit < DiagramScene.namesOnlyZoom { fit = zoom(margin: 0, on: 2 * 48) }
        return DiagramViewport(
            zoom: min(max(fit, zooms.lowerBound), 1), center: CGPoint(x: scene.width / 2, y: scene.height / 2)
        )
    }

    /// All of the scene for a person who asks for it. Where that would be too
    /// small to be seen, all of its width or height from the beginning, so it
    /// is scrolled in one direction.
    static func overview(of scene: CGSize, in window: CGSize) -> DiagramViewport {
        let whole = fitting(scene, in: window)
        guard whole.zoom <= zooms.lowerBound else { return whole }
        let wide = fitting(CGSize(width: scene.width, height: 0), in: window).zoom
        let tall = fitting(CGSize(width: 0, height: scene.height), in: window).zoom
        return wide >= tall
            ? DiagramViewport(zoom: wide, center: CGPoint(x: scene.width / 2, y: 0))
            : DiagramViewport(zoom: tall, center: CGPoint(x: 0, y: scene.height / 2))
    }

    /// What a diagram opens with: all of it, unless its text would be too
    /// small to read. Then the table to start from is in the middle, or at
    /// the top when it is taller than the window. Of a schema, all tables with
    /// lines are shown as long as their columns are.
    static func opening(_ drawing: DiagramDrawing, in window: CGSize) -> DiagramViewport {
        let fit = fitting(drawing.scene.size, in: window)
        guard fit.zoom < leastFit, let root = drawing.start.flatMap({ drawing.frame(of: $0) }) else { return fit }
        if drawing.root == nil {
            let connected = fitting(drawing.connectedSize, in: window)
            if connected.zoom >= DiagramScene.namesOnlyZoom { return connected }
        }
        let visibleHeight = window.height / largerThanFit
        let top = root.minY - DiagramPicture.margin + visibleHeight / 2
        return DiagramViewport(
            zoom: largerThanFit,
            center: CGPoint(x: root.midX, y: root.height + 2 * DiagramPicture.margin > visibleHeight ? top : root.midY)
        )
    }
}
