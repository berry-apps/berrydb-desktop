import BerryCore
import Foundation

/// The steps of a plan as `NSOutlineView` takes them: objects, since it tells
/// its items apart by identity. Built once away from the main thread and not
/// changed afterwards.
final class PlanOutline: Sendable {
    final class Item: Sendable {
        let text: PlanStepText
        let nativeName: String
        let children: [Item]

        init(text: PlanStepText, nativeName: String, children: [Item]) {
            self.text = text
            self.nativeName = nativeName
            self.children = children
        }

        /// The row as one sentence for VoiceOver.
        var spokenText: String {
            [text.step, text.target, text.reading].filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }

    let roots: [Item]
    /// Every step before the steps below it.
    let items: [Item]
    let deepestLevel: Int

    init(_ graph: PlanGraph) {
        let steps = graph.steps
        var names: [String: Set<String>] = [:]
        for object in steps.compactMap(\.object) where object.kind == .table {
            names[object.name.lowercased(), default: []].insert(object.planName.lowercased())
        }
        var children: [[Item]] = Array(repeating: [], count: steps.count)
        var roots: [Item] = [], items: [Item] = []
        items.reserveCapacity(steps.count)
        // A step comes after its parent, so from the end each one is complete
        // when it is reached.
        for step in steps.reversed() {
            let isReadTwice = step.object.map { (names[$0.name.lowercased()]?.count ?? 0) > 1 } ?? false
            let item = Item(
                text: PlanStepText(step, showsAlias: isReadTwice), nativeName: step.nativeName,
                children: children[step.id].reversed()
            )
            children[step.id] = []
            items.append(item)
            if let parent = step.parent { children[parent].append(item) } else { roots.append(item) }
        }
        self.roots = roots.reversed()
        self.items = items.reversed()
        deepestLevel = steps.map(\.depth).max() ?? 0
    }

    /// Less for a deep plan: at 14 points a level, 50 nested steps would push
    /// the text out of its column.
    var indentation: CGFloat { min(14, 200 / CGFloat(max(deepestLevel, 1))) }
}
