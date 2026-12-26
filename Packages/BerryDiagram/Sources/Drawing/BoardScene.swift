import CoreGraphics
import Foundation

extension DiagramScene {
    struct Area: Sendable, Equatable {
        let id: UUID
        let frame: CGRect
        let title: Text
        let color: Int
    }

    struct Note: Sendable, Equatable {
        let id: UUID
        let frame: CGRect
        let pieces: [NoteText.Piece]
        /// The middle of its table, to which a thin line leads.
        let table: CGPoint?
    }

    /// With the areas and the notes of a board, from which it was laid out.
    public init(
        _ placed: PlacedBoard, of model: DiagramModel, root: DiagramNodeID? = nil, labels: DiagramLabels = .english,
        measuring: some DiagramTextMeasuring
    ) {
        self.init(placed.layout, of: model, root: root, labels: labels, measuring: measuring)
        areas = placed.areas.map { area, frame in
            Area(
                id: area.id, frame: frame,
                title: Text(
                    string: area.title, role: .tableName, x: frame.minX + 12, width: frame.width - 24,
                    middle: frame.minY + DiagramBoard.Area.titleHeight / 2 + 2
                ), color: area.color
            )
        }
        let frames = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.frame) })
        notes = placed.notes.map { note, frame, text in
            Note(
                id: note.id, frame: frame,
                pieces: text.pieces.map { piece in
                    let text = piece.text
                    return .init(
                        text: Text(string: text.string, role: text.role, x: text.x + frame.minX, width: text.width, middle: text.middle + frame.minY),
                        link: piece.link
                    )
                },
                table: note.table.flatMap { frames[$0] }.map { CGPoint(x: $0.midX, y: $0.midY) }
            )
        }
    }

    // MARK: What is at a point

    public func link(at point: CGPoint, zoom: CGFloat) -> URL? {
        guard DiagramCloseness(zoom: zoom) == .everything, let note = notes.last(where: { $0.frame.contains(point) }) else { return nil }
        return note.pieces.first { piece in
            let text = piece.text
            return piece.link != nil && point.x >= text.x && point.x <= text.x + text.width && abs(point.y - text.middle) <= NoteText.lineHeight / 2
        }?.link
    }

    /// The pages that a note leads to, each once.
    public func links(ofNote id: UUID) -> [URL] {
        var links: [URL] = []
        for link in notes.first(where: { $0.id == id })?.pieces.compactMap(\.link) ?? [] where !links.contains(link) { links.append(link) }
        return links
    }

    /// The last note is on top.
    func note(at point: CGPoint) -> UUID? { notes.last { $0.frame.contains(point) }?.id }

    /// The area whose title is at the point. The rest of it is the canvas for
    /// the pointer, or a diagram full of areas could not be moved.
    func area(titledAt point: CGPoint) -> UUID? {
        areas.last { $0.frame.contains(point) && point.y <= $0.frame.minY + DiagramBoard.Area.titleHeight }?.id
    }

    public func frame(ofNote id: UUID) -> CGRect? { notes.first { $0.id == id }?.frame }
    public func frame(ofArea id: UUID) -> CGRect? { areas.first { $0.id == id }?.frame }
    /// In the order in which they are drawn.
    public var marks: [DiagramTarget] { areas.map { .area($0.id) } + notes.map { .note($0.id) } }
}
