import BerryDiagram
import SwiftUI

/// A small map of a diagram that is larger than the window, with a frame
/// around the part that is shown. A click or a drag moves there.
struct DiagramOverview: View {
    let drawing: DiagramDrawing
    let controls: DiagramCanvasControls

    private static let size = CGSize(width: 168, height: 120)

    /// Points of the map for one of the scene.
    private var scale: CGFloat {
        let scene = drawing.scene.size
        return min(Self.size.width / max(scene.width, 1), Self.size.height / max(scene.height, 1))
    }

    var body: some View {
        let scene = CGRect(origin: .zero, size: drawing.scene.size)
        let visible = controls.visible.intersection(scene)
        // A little is hidden by the margin of a diagram that fits.
        if !visible.isNull, visible.width < scene.width * 0.98 || visible.height < scene.height * 0.98 {
            ZStack(alignment: .topLeading) {
                DiagramOverviewCards(id: drawing.id, frames: drawing.cards.map(\.frame), root: drawing.rootFrame, scale: scale)
                    .equatable()
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 1.5)
                    .background(Color.accentColor.opacity(0.12))
                    .frame(width: max(visible.width * scale, 4), height: max(visible.height * scale, 4))
                    .offset(x: visible.minX * scale, y: visible.minY * scale)
            }
            .frame(width: scene.width * scale, height: scene.height * scale, alignment: .topLeading)
            .padding(4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                controls.view?.center(on: CGPoint(x: (drag.location.x - 4) / scale, y: (drag.location.y - 4) / scale))
            })
            .padding(10)
            // The list and the keys lead to every table.
            .accessibilityHidden(true)
        }
    }
}

/// Apart from the frame, which is drawn again with every step of a scroll.
private struct DiagramOverviewCards: View, Equatable {
    let id: UUID
    let frames: [CGRect]
    let root: CGRect?
    let scale: CGFloat

    nonisolated static func == (one: Self, other: Self) -> Bool { one.id == other.id }

    var body: some View {
        Canvas { context, _ in
            func path(_ frames: [CGRect]) -> Path {
                Path { path in
                    for frame in frames {
                        path.addRect(CGRect(
                            x: frame.minX * scale, y: frame.minY * scale, width: max(frame.width * scale, 1), height: max(frame.height * scale, 1)
                        ))
                    }
                }
            }
            context.fill(path(frames), with: .color(.secondary.opacity(0.6)))
            if let root { context.fill(path([root]), with: .color(.primary)) }
        }
    }
}
