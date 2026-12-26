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
        /// Nil for a step that runs once.
        let repeats: PlanRepeats?
        let children: [Item]

        init(step: PlanStep, text: PlanStepText, numbers: PlanStepNumbers?, repeats: PlanRepeats?, children: [Item]) {
            self.step = step
            self.repeats = repeats
            self.text = text
            self.numbers = numbers
            self.children = children
        }

        /// What was expected of a step that gave far more rows, or fewer.
        var farOff: String? {
            guard numbers?.isFarOff == true, let expected = step.estimate?.rows else { return nil }
            return L("Expected \(PlanNumberText.count(expected)) rows in each run.")
        }

        /// The row as one sentence for VoiceOver.
        func spokenText(basis: PlanWeights.Basis) -> String {
            var parts = [text.action, text.target, text.native]
            if let numbers, let share = numbers.share {
                let amount = PlanNumberText.share(share, isApproximate: numbers.isApproximate) { L($0) }
                parts.append(basis == .time ? L("\(amount) of the time") : L("\(amount) of the estimated cost"))
                if numbers.isHeaviest { parts.append(L("the heaviest step")) }
            }
            if let farOff { parts.append(farOff) }
            return parts.filter { !$0.isEmpty }.joined(separator: ", ")
        }

        /// The step for somebody who does not see the table: PostgreSQL's
        /// line with its numbers as the server wrote them, the share, and
        /// the conditions below.
        var copiedLines: [String] {
            guard let numbers else { return [text.native] }
            var line = text.native
            // MySQL's text has both, except where the step is a single word.
            let isWhole = line.contains(" on ") && step.value("Node Type") == nil
            if !isWhole, case .named(let index, _) = step.object?.index { line += " using \(index)" }
            if !isWhole, let object = step.object {
                line += " on \(object.name)" + (object.planName == object.name ? "" : " \(object.planName)")
            }
            if let start = step.value("Startup Cost"), let total = step.value("Total Cost"), let rows = step.value("Plan Rows") {
                line += "  (cost=\(start)..\(total) rows=\(rows))"
            } else if let estimate = step.estimate {
                line += estimate.cost.map { "  (cost=\(PlanNumberText.cost($0)) rows=" } ?? "  (rows="
                line += PlanNumberText.count(estimate.rows) + ")"
            }
            if let rows = step.value("Actual Rows"), let loops = step.value("Actual Loops") {
                let time = step.value("Actual Startup Time").flatMap { start in
                    step.value("Actual Total Time").map { "time=\(start)..\($0) " }
                }
                line += " (actual \(time ?? "")rows=\(rows) loops=\(loops))"
            }
            if numbers.share != nil { line += "  " + numbers.shareText }
            return [line] + PlanStepParts(step).conditions.map { "\($0.name): \($0.values.joined(separator: ", "))" }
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
    /// Of a statement that ran, in milliseconds.
    let executionTime: Double?
    /// What the server told about the plan as a whole.
    let attributes: [PlanAttribute]
    /// The step to look at first.
    let start: Item?
    /// What can make the statement slow. Their steps are positions in
    /// `items`.
    let findings: PlanFindings

    /// `marksHeaviest` is false for a plan in which no step is worth it.
    init(_ graph: PlanGraph, marksHeaviest: Bool = false, findings: PlanFindings = PlanFindings()) {
        self.findings = findings
        let weights = graph.weights.weights
        // MariaDB has times that cannot be shared out.
        let hasTimes = graph.steps.contains { $0.measured?.time != nil }, hasEstimates = graph.steps.contains { $0.estimate != nil }
        basis = weights?.basis ?? (hasTimes ? .time : hasEstimates ? .cost : nil)
        hasShares = weights != nil && graph.steps.count > 1
        isMeasured = graph.kind == .actual
        totalCost = weights.flatMap { $0.basis == .cost ? $0.total : nil }
        executionTime = graph.executionTime
        attributes = graph.attributes
        let steps = graph.steps, repeats = graph.repeats, farOff = graph.stepsFarFromExpected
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
            numbers?.isFarOff = farOff.contains(step.id)
            if hasShares, let weights {
                numbers?.share = weights.shares[step.id]
                numbers?.isApproximate = weights.isApproximate[step.id]
                numbers?.isHeaviest = marksHeaviest && step.id == weights.heaviest
                numbers?.shareWithStepsBelow = below.reduce(weights.shares[step.id]) {
                    $0 + ($1.numbers?.shareWithStepsBelow ?? 0)
                }
            }
            let item = Item(
                step: step, text: PlanStepText(step, repeats: repeats[step.id], showsAlias: isReadTwice),
                numbers: numbers, repeats: repeats[step.id], children: below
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

    /// `items` as text, each step below the one it belongs to.
    static func copiedText(of items: [Item]) -> String {
        let top = items.map(\.step.depth).min() ?? 0
        return items.flatMap { item in
            let level = item.step.depth - top
            return item.copiedLines.enumerated().map { index, line in
                let isBelow = level > 0 && item.numbers != nil
                let indentation = String(repeating: " ", count: item.numbers == nil ? 0 : 6 * level)
                return indentation + (index > 0 ? "  " : isBelow ? "->  " : "") + line
            }
        }.joined(separator: "\n")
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
