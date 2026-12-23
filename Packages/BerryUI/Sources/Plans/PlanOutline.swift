import BerryCore
import Foundation

/// The steps of a plan as `NSOutlineView` takes them: objects, since it tells
/// its items apart by identity. Built once away from the main thread and not
/// changed afterwards.
final class PlanOutline: Sendable {
    final class Item: Sendable {
        let step: PlanStep
        let text: PlanStepText
        /// Nil for a plan without costs and times.
        let numbers: PlanStepNumbers?
        let children: [Item]

        init(step: PlanStep, text: PlanStepText, numbers: PlanStepNumbers?, children: [Item]) {
            self.step = step
            self.text = text
            self.numbers = numbers
            self.children = children
        }

        /// The row as one sentence for VoiceOver.
        func spokenText(basis: PlanWeights.Basis) -> String {
            var parts = [text.action, text.target, text.native]
            if let numbers, let share = numbers.share {
                let amount = PlanNumberText.share(share, isApproximate: numbers.isApproximate) { L($0) }
                parts.append(basis == .time ? L("\(amount) of the time") : L("\(amount) of the estimated cost"))
                if numbers.isHeaviest { parts.append(L("the heaviest step")) }
            }
            return parts.filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }

    let roots: [Item]
    /// Every step before the steps below it.
    let items: [Item]
    let deepestLevel: Int
    /// What the shares and amounts are; nil when the plan has no numbers.
    let basis: PlanWeights.Basis?
    let hasShares: Bool
    let isMeasured: Bool
    /// The cost of the whole plan; nil where the server gave none that can
    /// be compared.
    let totalCost: Double?
    /// The step to look at first.
    let start: Item?

    /// `marksHeaviest` is false for a plan in which no step is worth it.
    init(_ graph: PlanGraph, marksHeaviest: Bool = false) {
        let weights = graph.weights.weights
        basis = weights?.basis ?? (graph.steps.contains { $0.estimate != nil } ? .cost : nil)
        hasShares = weights != nil && graph.steps.count > 1
        isMeasured = graph.kind == .actual
        totalCost = weights.flatMap { $0.basis == .cost ? $0.total : nil }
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
            let below: [Item] = children[step.id].reversed()
            var numbers = basis.map { PlanStepNumbers(step, basis: $0) }
            if hasShares, let weights {
                numbers?.share = weights.shares[step.id]
                numbers?.isApproximate = weights.isApproximate[step.id]
                numbers?.isHeaviest = marksHeaviest && step.id == weights.heaviest
                numbers?.shareWithStepsBelow = below.reduce(weights.shares[step.id]) {
                    $0 + ($1.numbers?.shareWithStepsBelow ?? 0)
                }
            }
            let item = Item(
                step: step, text: PlanStepText(step, showsAlias: isReadTwice), numbers: numbers, children: below
            )
            children[step.id] = []
            items.append(item)
            if let parent = step.parent { children[parent].append(item) } else { roots.append(item) }
        }
        self.roots = roots.reversed()
        self.items = items.reversed()
        deepestLevel = steps.map(\.depth).max() ?? 0
        start = self.items.first { $0.numbers?.isHeaviest == true } ?? self.items.first
    }

    /// Whether the steps below `item` are shown at first. In a large plan the
    /// branches that take next to nothing stay closed.
    func isOpenAtFirst(_ item: Item) -> Bool {
        guard hasShares, items.count > Self.stepsShownWhole, let numbers = item.numbers else { return true }
        return numbers.shareWithStepsBelow >= 0.01
    }

    private static let stepsShownWhole = 200

    /// Less for a deep plan: at 14 points a level, 50 nested steps would push
    /// the text out of its column.
    var indentation: CGFloat { min(14, 200 / CGFloat(max(deepestLevel, 1))) }
}
