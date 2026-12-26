import BerryCore
import BerryDriverKit
import Foundation

extension TabFacts {
    /// A plan with what the app found in it, then its steps. With a step
    /// selected, that one and those next to it come first.
    /// - Parameters:
    ///   - isOwn: Whether the person at this Mac wrote the statement. That of
    ///     another session never is.
    ///   - known: The columns of the tables it reads.
    init(
        _ plan: PlanResult, _ buffer: ResultBuffer, step selected: Int?, isOwn: Bool = true, _ reader: TabReader, knowing known: [String] = []
    ) {
        let statement = isOwn ? reader.own(plan.statement, knowing: known) : reader.statement(plan.statement, knowing: known)
        var lines = ["The plan of a statement on \(plan.engineName).", "Statement: \(statement)"]
        guard case .plan(let summary, let outline)? = plan.reading else {
            self.init(lines + Self.reason(for: plan, buffer, reader, known))
            return
        }
        lines.append(outline.isMeasured
            ? "The statement ran, so the plan has measured numbers."
            : "The statement was not run: the numbers are estimates of the server.")
        if let time = outline.executionTime { lines.append("Running it took \(Self.milliseconds(time)).") }
        if let cost = outline.totalCost { lines.append("Estimated cost of the whole plan: \(Self.number(cost)).") }
        if let limit = plan.missingRowLimit { lines.append("Running the statement here would add a limit of \(limit) rows, which the plan does not have.") }
        let text = PlanSummaryText(summary, engine: plan.engineName, bundle: Self.english)
        var said: [String] = [text.headline]
        said += text.notes
        if let advice = text.advice { said.append(advice) }
        lines.append("The app says about it: \(said.joined(separator: " "))")
        if let warning = plan.warning { lines.append(warning.title) }
        if outline.findings.list.isEmpty {
            lines.append(outline.findings.hasNumbers ? "The app found nothing else that stands out." : "The plan has no numbers to check.")
        }

        let names = known + outline.items.compactMap(\.step.object).flatMap { [$0.name, $0.planName] }
        let findings = outline.findings.list.map { finding in
            (step: finding.step, entry: Entry(.finding, nil) {
                let words = PlanFindingText(finding, in: outline, engine: plan.engineName, bundle: Self.english)
                let place = finding.step.map { "step \($0 + 1), \(Self.title(of: outline.items[$0].step))" } ?? "the whole plan"
                return "Finding about \(place): \(words.observation) \(words.direction)"
            })
        }
        let steps = outline.items.map { item in Self.entry(of: item, reader, names) }
        guard let selected, steps.indices.contains(selected) else {
            self.init(lines, findings.map(\.entry) + steps)
            return
        }
        lines.append("Selected: step \(selected + 1).")
        let near = outline.items.indices.filter { index in
            let step = outline.items[index].step
            return index != selected && (step.parent == selected || outline.items[selected].step.parent == index)
        }
        let others = outline.items.indices.filter { $0 != selected && !near.contains($0) }
        var entries: [Entry] = [steps[selected]]
        entries += findings.filter { $0.step == selected }.map(\.entry)
        entries += near.map { steps[$0] }
        entries += findings.filter { $0.step != selected }.map(\.entry)
        entries += others.map { steps[$0] }
        self.init(lines, entries)
    }

    private static func reason(for plan: PlanResult, _ buffer: ResultBuffer, _ reader: TabReader, _ known: [String]) -> [String] {
        switch plan.reading {
        case .plan?: return []
        case .noSteps?: return ["The server answered with a plan that has no steps."]
        case .unreadable(let isTooLarge)?:
            return [isTooLarge ? "The plan is too large to be read as steps." : "The plan could not be read as steps. It is shown as the rows it came in."]
        case .stopped?: return ["It was stopped before the plan was here."]
        case .notMeasured(let notice)?:
            let detail = notice.detail.map { [reader.error($0, of: plan.statement, knowing: known)] } ?? []
            return ["There is no plan. \(notice.title)"] + detail
        case nil: return state(of: buffer, reader, statement: plan.statement, knowing: known)
        }
    }

    private static func entry(of item: PlanOutline.Item, _ reader: TabReader, _ names: [String]) -> Entry {
        let step = item.step
        return Entry(.step, [title(of: step), step.object?.name ?? ""].joined(separator: " ")) {
            var head = "Step \(step.id + 1)" + (step.parent.map { ", below step \($0 + 1)" } ?? "") + ": " + title(of: step)
            if let object = step.object {
                head += " on \(name(object.schema, object.name))"
                if object.planName != object.name { head += " as \(name(object.planName))" }
                switch object.index {
                case .named(let index, _)?: head += " by the index \(name(index))"
                case .primaryKey?: head += " by the primary key"
                case .temporary?: head += " by a temporary index"
                case nil: break
                }
            }
            var lines = [head], numbers: [String] = []
            if let estimate = step.estimate {
                numbers.append("expected \(number(estimate.rows)) rows" + (estimate.cost.map { ", cost \(number($0))" } ?? ""))
            }
            if let measured = step.measured {
                let time = measured.time.map { ", \(milliseconds($0))" } ?? ""
                numbers.append("measured \(number(measured.rows)) rows in \(number(measured.runs)) runs\(time)")
            }
            if let share = item.numbers?.share { numbers.append("\(Int((share * 100).rounded()))% of the plan") }
            if item.numbers?.isHeaviest == true { numbers.append("the heaviest step") }
            if item.numbers?.isFarOff == true { numbers.append("far from what the server expected") }
            if !numbers.isEmpty { lines.append("  " + numbers.joined(separator: "; ")) }
            let parts = PlanStepParts(step)
            for condition in parts.conditions {
                // A part of a statement, which can have the values of it.
                let text = reader.statement(condition.values.joined(separator: ", "), knowing: names)
                lines.append("  \(condition.name): \(cut(text, to: 1_000))")
            }
            // Counts of the server. Anything else can repeat a value.
            let counts = parts.others.filter { $0.values.count == 1 && (Double($0.values[0]) ?? 0) != 0 }
            if !counts.isEmpty { lines.append("  " + counts.map { "\($0.name): \($0.values[0])" }.joined(separator: "; ")) }
            return lines.joined(separator: "\n")
        }
    }

    /// The server's name for a step. MySQL puts the condition behind it.
    private static func title(of step: PlanStep) -> String {
        let name = step.nativeName.prefix { !":('\"".contains($0) }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private static func number(_ value: Double) -> String {
        guard value.isFinite, abs(value) < 1e15 else { return "\(value)" }
        return value == value.rounded() ? "\(Int(value))" : String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func milliseconds(_ value: Double) -> String { "\(number(value)) ms" }

    /// The texts of the app are in the language of the Mac. For a reader that
    /// gets the same facts everywhere they are taken from the English table.
    nonisolated static let english: Bundle = {
        guard let path = berryModuleBundle.path(forResource: "en", ofType: "lproj"), let bundle = Bundle(path: path) else { return berryModuleBundle }
        return bundle
    }()
}

extension TabFacts.Kind {
    static let finding = Self("finding")
    static let step = Self("step")
}
