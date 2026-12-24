import AppKit
import BerryDiagram

/// Where an arrow key leads.
enum DiagramStep {
    case up, down, left, right
    /// Along a foreign key.
    case toParent, toChild

    init?(_ event: NSEvent) {
        let isFollowing = event.modifierFlags.contains(.option)
        guard event.modifierFlags.isDisjoint(with: [.command, .shift, .control]) else { return nil }
        switch event.specialKey {
        // Option is often still down after the step onto a line.
        case .upArrow?: self = .up
        case .downArrow?: self = .down
        case .leftArrow?: self = isFollowing ? .toParent : .left
        case .rightArrow?: self = isFollowing ? .toChild : .right
        default: return nil
        }
    }
}

/// The keys among which up and down move: those that leave a table, or those
/// that refer to it.
struct DiagramTrail: Equatable {
    let table: DiagramNodeID
    let isToParents: Bool
}

extension DiagramDrawing {
    /// The tables as up and down pass them: each layer from top to bottom,
    /// then the next one, so that every table can be reached.
    var tablesInOrder: [DiagramNodeID] {
        cards.filter { $0.id != Self.omittedTables }
            .sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }.map(\.id)
    }

    /// What is selected after an arrow key. Nil where there is nothing in
    /// that direction.
    func target(
        _ step: DiagramStep, from selected: DiagramTarget?, on trail: DiagramTrail?
    ) -> (target: DiagramTarget, trail: DiagramTrail?)? {
        switch selected {
        case nil:
            return (frame(of: root) == nil ? tablesInOrder.first : root).map { (target: .table($0), trail: nil) }
        case .table(let table):
            switch step {
            case .up, .down: return next(to: table, in: tablesInOrder, isBack: step == .up).map { (target: .table($0), trail: nil) }
            case .left, .right: return nearest(to: table, isLeft: step == .left).map { (target: .table($0), trail: nil) }
            case .toParent, .toChild:
                let trail = DiagramTrail(table: table, isToParents: step == .toParent)
                return keys(on: trail).first.map { (target: .keys([$0]), trail: trail) }
            }
        case .keys(let ids):
            guard let key = model.relationships.first(where: { ids.contains($0.id) }) else { return nil }
            switch step {
            case .up, .down:
                let trail = trail ?? DiagramTrail(table: key.child, isToParents: true)
                return next(to: key.id, in: keys(on: trail), isBack: step == .up).map { (target: .keys([$0]), trail: trail) }
            // A parent is left of its child, wherever the keys allow it.
            case .left, .toParent: return frame(of: key.parent).map { _ in (target: .table(key.parent), trail: nil) }
            case .right, .toChild: return (target: .table(key.child), trail: nil)
            }
        }
    }

    private func next<Item: Equatable>(to item: Item, in items: [Item], isBack: Bool) -> Item? {
        guard let index = items.firstIndex(of: item) else { return items.first }
        let next = index + (isBack ? -1 : 1)
        return items.indices.contains(next) ? items[next] : nil
    }

    /// The nearest table that is wholly on that side, where the next layer
    /// counts as nearer than one farther away at the same height.
    private func nearest(to table: DiagramNodeID, isLeft: Bool) -> DiagramNodeID? {
        guard let from = frame(of: table) else { return nil }
        func distance(_ frame: CGRect) -> CGFloat? {
            let across = isLeft ? from.minX - frame.maxX : frame.minX - from.maxX
            return across < 0 ? nil : across + max(frame.minY - from.maxY, from.minY - frame.maxY, 0)
        }
        let candidates: [(table: DiagramNodeID, distance: CGFloat)] = tablesInOrder.compactMap { id in
            frame(of: id).flatMap(distance).map { (table: id, distance: $0) }
        }
        return candidates.min { $0.distance < $1.distance }?.table
    }

    /// From top to bottom.
    private func keys(on trail: DiagramTrail) -> [String] {
        let keys = model.relationships.filter { (trail.isToParents ? $0.child : $0.parent) == trail.table }.map(\.id)
        let places = Dictionary(uniqueKeysWithValues: keys.map { ($0, scene.place(ofKey: $0)?.start ?? .zero) })
        return keys.sorted { (places[$0]!.y, places[$0]!.x, $0) < (places[$1]!.y, places[$1]!.x, $1) }
    }
}
