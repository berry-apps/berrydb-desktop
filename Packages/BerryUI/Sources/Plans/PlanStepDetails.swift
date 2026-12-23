import BerryCore
import SwiftUI

/// Everything the server told about one step, beside the table: what it does
/// in words, its numbers, its conditions, then the rest under the server's
/// own names.
struct PlanStepDetails: View {
    let item: PlanOutline.Item?
    let basis: PlanWeights.Basis
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: item?.text.native ?? L("Step Details")).font(.headline).textSelection(.enabled)
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("Close"))
            }
            .padding(.horizontal, BerryTheme.Space.md)
            .padding(.vertical, BerryTheme.Space.sm + 2)
            Divider()
            if let item {
                PlanStepFacts(item: item, basis: basis)
                    // The list of output columns closes again for another
                    // step.
                    .id(ObjectIdentifier(item))
            } else {
                Text(L("Select a step to see its details."))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct PlanStepFacts: View {
    let item: PlanOutline.Item
    let basis: PlanWeights.Basis
    @State private var showsWholeOutput = false

    /// A table can have hundreds of columns, and each of them is a line.
    private static let shownColumns = 20

    var body: some View {
        let parts = PlanStepParts(item.step)
        ScrollView {
            VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
                VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                    if let object = parts.object { Text(verbatim: object).fontWeight(.medium) }
                    ForEach(item.text.explanation, id: \.self) { Text(verbatim: $0) }
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.md, verticalSpacing: 3) {
                    ForEach(PlanStepFact.facts(of: item, basis: basis)) { fact in
                        GridRow {
                            Text(verbatim: fact.name).foregroundStyle(.secondary)
                            Text(verbatim: fact.value).monospacedDigit()
                        }
                    }
                }
                ForEach(parts.conditions, id: \.name) { attribute in
                    value(attribute.name, attribute.values.joined(separator: ", "))
                }
                if !parts.others.isEmpty {
                    Divider()
                    Text(L("As the server reports it")).font(.callout.weight(.medium))
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.md, verticalSpacing: 3) {
                        ForEach(Array(parts.others.enumerated()), id: \.offset) { _, attribute in
                            GridRow {
                                Text(verbatim: attribute.name).foregroundStyle(.secondary)
                                Text(verbatim: attribute.values.joined(separator: ", "))
                            }
                        }
                    }
                    .font(.callout)
                }
                if !parts.output.isEmpty { output(parts.output) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(BerryTheme.Space.md)
        }
    }

    private func value(_ name: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: name).font(.callout).foregroundStyle(.secondary)
            Text(verbatim: text).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func output(_ columns: [String]) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            let shown = showsWholeOutput ? columns : Array(columns.prefix(Self.shownColumns))
            value("Output", shown.joined(separator: "\n"))
            if shown.count < columns.count {
                Button(L("Show All \(columns.count)")) { showsWholeOutput = true }.buttonStyle(.link)
            }
        }
    }
}

/// The attributes of a step in the order of the details.
struct PlanStepParts {
    var object: String?
    /// What rows are compared, sorted or grouped by.
    var conditions: [PlanAttribute] = []
    var output: [String] = []
    var others: [PlanAttribute] = []

    private static let conditionNames: Set<String> = [
        "Index Cond", "Recheck Cond", "TID Cond", "Hash Cond", "Merge Cond", "Join Filter", "Filter",
        "One-Time Filter", "Run Condition", "Order By", "Sort Key", "Presorted Key", "Group Key", "Cache Key",
    ]

    init(_ step: PlanStep) {
        object = step.object.map { object in object.schema.map { "\($0).\(object.name)" } ?? object.name }
        for attribute in step.attributes {
            if attribute.name == "Output" {
                output = attribute.values
            } else if Self.conditionNames.contains(attribute.name) {
                conditions.append(attribute)
            } else if !attribute.values.isEmpty {
                others.append(attribute)
            }
        }
    }
}

struct PlanStepFact: Identifiable, Equatable {
    var name: String
    var value: String
    var id: String { name }

    static func facts(of item: PlanOutline.Item, basis: PlanWeights.Basis) -> [PlanStepFact] {
        let step = item.step, isLeaf = item.children.isEmpty
        var facts: [PlanStepFact] = []
        func add(_ name: String, _ value: String?) {
            if let value { facts.append(PlanStepFact(name: name, value: value)) }
        }
        if let numbers = item.numbers, numbers.share != nil {
            add(basis == .time ? L("Part of the time") : L("Part of the cost"), numbers.shareText)
        }
        if let measured = step.measured {
            add(L("Rows"), PlanNumberText.count(measured.rows))
            add(L("Runs"), PlanNumberText.count(measured.runs))
            add(isLeaf ? L("Time") : L("Time with the steps below"), measured.time.map { PlanNumberText.time($0) })
        }
        if let estimate = step.estimate {
            let isRepeated = step.measured == nil && ((step.timesStarted ?? 1) > 1 || step.repetition != nil)
            add(isRepeated ? L("Estimated rows, each run") : L("Estimated rows"), PlanNumberText.count(estimate.rows))
            if isRepeated { add(L("Estimated runs"), step.timesStarted.map { PlanNumberText.count($0) }) }
            let cost = switch (isLeaf, isRepeated) {
            case (true, false): L("Cost")
            case (true, true): L("Cost, each run")
            case (false, false): L("Cost with the steps below")
            case (false, true): L("Cost with the steps below, each run")
            }
            add(cost, PlanNumberText.cost(estimate.cost))
        }
        return facts
    }
}
