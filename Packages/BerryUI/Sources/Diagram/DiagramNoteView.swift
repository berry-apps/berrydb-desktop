import SwiftUI

/// What is said on the canvas and where, in points of the view around it.
struct PlacedDiagramNote {
    let text: DiagramNote
    let place: CGPoint
    /// What it is about: around all lines and the place, and each lit row.
    let line: CGRect
    let rows: [CGRect]
}

/// Says beside the pointer what is under it.
struct DiagramNoteView: View {
    let controls: DiagramCanvasControls

    var body: some View {
        if let note = controls.note {
            BesidePointer(pointer: note.place, line: note.line, rows: note.rows) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: note.text.title).fontWeight(.semibold)
                    ForEach(Array(note.text.sentences.enumerated()), id: \.offset) { Text(verbatim: $0.element) }
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                // No material: names of columns would show through the words.
                .background {
                    RoundedRectangle(cornerRadius: BerryTheme.Radius.bento).fill(Color(nsColor: .windowBackgroundColor))
                        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                }
                .overlay { RoundedRectangle(cornerRadius: BerryTheme.Radius.bento).strokeBorder(.separator) }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Places a view near the pointer and within the space there is, below rather
/// than above. It covers the line only where there is no other room, and a row
/// only where the next place is far away.
struct BesidePointer: Layout {
    let pointer: CGPoint
    let line: CGRect
    let rows: [CGRect]
    private static let widest: CGFloat = 380
    private static let margin: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        for view in subviews {
            let size = view.sizeThatFits(.init(width: min(Self.widest, bounds.width - 2 * Self.margin), height: nil))
            view.place(at: Self.origin(of: size, beside: pointer, line: line, rows: rows, in: bounds.size).applying(.init(translationX: bounds.minX, y: bounds.minY)), proposal: .init(size))
        }
    }

    static func origin(of size: CGSize, beside pointer: CGPoint, line: CGRect, rows: [CGRect], in space: CGSize) -> CGPoint {
        let nearest = CGPoint(x: max(margin, min(pointer.x + 8, space.width - size.width - margin)), y: pointer.y + 20)
        let room = CGRect(origin: .zero, size: space).insetBy(dx: margin - 1, dy: margin - 1)
        var best: (origin: CGPoint, distance: CGFloat)?
        for y in [nearest.y, pointer.y - 20 - size.height, line.maxY + margin, line.minY - margin - size.height] {
            for x in [nearest.x, line.maxX + margin, line.minX - margin - size.width] {
                let place = CGRect(x: x, y: y, width: size.width, height: size.height)
                guard room.contains(place) else { continue }
                let away = hypot(max(place.minX - pointer.x, 0, pointer.x - place.maxX), max(place.minY - pointer.y, 0, pointer.y - place.maxY))
                let distance = away + (place.intersects(line) ? space.width + space.height : 0) + (rows.contains(where: place.intersects) ? 200 : 0)
                if distance < best?.distance ?? .infinity { best = (origin: place.origin, distance: distance) }
            }
        }
        return best?.origin ?? nearest
    }
}
