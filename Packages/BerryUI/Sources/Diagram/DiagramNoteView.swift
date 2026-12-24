import SwiftUI

/// Says beside the pointer what is under it.
struct DiagramNoteView: View {
    let controls: DiagramCanvasControls

    var body: some View {
        if let note = controls.note {
            BesidePointer(pointer: note.place) {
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

/// Places a view below the pointer, or above it where there is no room, and
/// within the space there is.
struct BesidePointer: Layout {
    let pointer: CGPoint
    private static let widest: CGFloat = 380
    private static let margin: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        for view in subviews {
            let size = view.sizeThatFits(.init(width: min(Self.widest, bounds.width - 2 * Self.margin), height: nil))
            view.place(at: Self.origin(of: size, beside: pointer, in: bounds.size).applying(.init(translationX: bounds.minX, y: bounds.minY)), proposal: .init(size))
        }
    }

    static func origin(of size: CGSize, beside pointer: CGPoint, in space: CGSize) -> CGPoint {
        let below = pointer.y + 20
        let above = pointer.y - 12 - size.height
        let isRoomBelow = below + size.height + margin <= space.height
        return CGPoint(
            x: max(margin, min(pointer.x + 8, space.width - size.width - margin)),
            y: isRoomBelow || above < margin ? below : above
        )
    }
}
