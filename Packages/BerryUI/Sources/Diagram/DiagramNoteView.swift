import SwiftUI

/// What is said on the canvas and where, in points of the view around it.
struct PlacedDiagramNote {
    let text: DiagramNote
    let place: CGPoint
    /// The lines it is about, with the place.
    let lit: CGRect
}

/// Says beside the pointer what is under it.
struct DiagramNoteView: View {
    let controls: DiagramCanvasControls

    var body: some View {
        if let note = controls.note {
            BesidePointer(pointer: note.place, lit: note.lit) {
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
/// than above. It covers what is lit only where there is no other room.
struct BesidePointer: Layout {
    let pointer: CGPoint
    let lit: CGRect
    private static let widest: CGFloat = 380
    private static let margin: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        for view in subviews {
            let size = view.sizeThatFits(.init(width: min(Self.widest, bounds.width - 2 * Self.margin), height: nil))
            view.place(at: Self.origin(of: size, beside: pointer, lit: lit, in: bounds.size).applying(.init(translationX: bounds.minX, y: bounds.minY)), proposal: .init(size))
        }
    }

    static func origin(of size: CGSize, beside pointer: CGPoint, lit: CGRect, in space: CGSize) -> CGPoint {
        let nearest = CGPoint(x: max(margin, min(pointer.x + 8, space.width - size.width - margin)), y: pointer.y + 20)
        let room = CGRect(origin: .zero, size: space).insetBy(dx: margin - 1, dy: margin - 1)
        var best: (origin: CGPoint, distance: CGFloat)?
        for y in [nearest.y, pointer.y - 20 - size.height, lit.maxY + margin, lit.minY - margin - size.height] {
            for x in [nearest.x, lit.maxX + margin, lit.minX - margin - size.width] {
                let place = CGRect(x: x, y: y, width: size.width, height: size.height)
                guard room.contains(place) else { continue }
                let away = hypot(max(place.minX - pointer.x, 0, pointer.x - place.maxX), max(place.minY - pointer.y, 0, pointer.y - place.maxY))
                // Farther than any place that leaves the line uncovered.
                let distance = place.intersects(lit) ? away + space.width + space.height : away
                if distance < best?.distance ?? .infinity { best = (origin: place.origin, distance: distance) }
            }
        }
        return best?.origin ?? nearest
    }
}
