/// Which reads of a PostgreSQL plan are certain to happen and to go through
/// everything. The rules follow the executor (`src/backend/executor`).
extension PostgresPlanTree {
    private struct Certainty: Equatable {
        /// Whether the step runs at all.
        var runs = false
        /// Whether a run goes on until there are no more rows.
        var ends = false
    }

    /// Marks the reads that can end before they are through, or never start.
    mutating func markReadsThatMayStopEarly() {
        let certain = certainties(whateverIsEmpty: true), expected = certainties(whateverIsEmpty: false)
        for id in steps.indices {
            // A sample is a part of the table by its nature.
            guard nodes[id].type != "Sample Scan", expected[id] == Certainty(runs: true, ends: true) else {
                updateStep(id) { $0.mayStopEarly = true }
                continue
            }
            if certain[id] == Certainty(runs: true, ends: true) { continue }
            updateStep(id) {
                $0.mayStopEarly = true
                $0.isWholeUnlessEmpty = true
            }
        }
    }

    /// By step. With `whateverIsEmpty` this holds also when some inputs have
    /// no rows; without it a step that needs a row from elsewhere to run has
    /// one.
    private func certainties(whateverIsEmpty: Bool) -> [Certainty] {
        var certainties = Array(repeating: Certainty(), count: steps.count)
        // A shared result is read as far as the steps that name it want, and
        // those come later in the plan, so a step is looked at again when
        // more turns out to be certain. That happens twice at most.
        let builders = buildersByReader()
        var waiting = steps.indices.filter { steps[$0].parent == nil }.map { ($0, Certainty(runs: true, ends: true)) }
        // A statement that writes runs to its end whoever reads its rows.
        waiting += steps.filter { step in
            if case .sharedResult = step.role { nodes[step.id].type == "ModifyTable" } else { false }
        }.map { ($0.id, Certainty(runs: true, ends: true)) }
        while let (id, found) = waiting.popLast() {
            let known = certainties[id]
            var now = Certainty(runs: known.runs || found.runs, ends: known.ends || found.ends)
            if let measured = steps[id].measured { now.runs = measured.runs > 0 }
            guard now != known else { continue }
            certainties[id] = now
            for child in nodes[id].children {
                if case .sharedResult = steps[child].role { continue }
                waiting.append((child, certainty(of: child, below: id, now, whateverIsEmpty: whateverIsEmpty)))
            }
            if let builder = builders[id] { waiting.append((builder, now)) }
        }
        return certainties
    }

    private func certainty(
        of id: Int, below parent: Int, _ above: Certainty, whateverIsEmpty: Bool
    ) -> Certainty {
        switch steps[id].role {
        // One row is asked for, or a look whether there is any, and only when
        // a row above needs it.
        case .valueBefore: return Certainty(runs: !whateverIsEmpty, ends: false)
        case .expression: return Certainty(runs: above.runs && !whateverIsEmpty, ends: isHashed(id, in: parent))
        case .child, .outer, .inner, .sharedResult: break
        }
        let isInner = steps[id].role == .inner
        switch nodes[parent].type {
        case "Limit", "Merge Join": return Certainty(runs: above.runs, ends: false)
        // These take everything from below before they give the first row.
        case "Sort", "Hash", "ModifyTable": return Certainty(runs: above.runs, ends: true)
        case "Aggregate":
            let isSorted = steps[parent].nativeName.hasSuffix("GroupAggregate")
            return Certainty(runs: above.runs, ends: !isSorted || above.ends)
        case "WindowAgg":
            // `row_number() <= 5` ends the read after the fifth row.
            return Certainty(runs: above.runs, ends: above.ends && value("Run Condition", of: parent) == nil)
        case "Result":
            // A condition without columns is looked at before anything is
            // read.
            return Certainty(runs: above.runs && value("One-Time Filter", of: parent) == nil, ends: above.ends)
        case "Nested Loop":
            guard isInner else { return above }
            let endsAtFirstMatch = value("Inner Unique", of: parent) == "true"
                || ["Semi", "Anti"].contains(value("Join Type", of: parent) ?? "")
            return Certainty(runs: above.runs && !whateverIsEmpty, ends: above.ends && !endsAtFirstMatch)
        case "Hash Join" where whateverIsEmpty: return certainty(belowHashJoin: parent, isInner: isInner, above)
        case "SetOp" where nodes[parent].children.count > 1:
            // A hashed one gives up only when the first input is empty.
            let ends = !whateverIsEmpty && value("Strategy", of: parent) == "Hashed"
            return Certainty(runs: above.runs && !(isInner && whateverIsEmpty), ends: ends)
        case "Recursive Union" where isInner: return Certainty(runs: above.runs && !whateverIsEmpty, ends: above.ends)
        case "Append", "Merge Append":
            // Partitions are left out when a value that is only known during
            // the run rules them out.
            let dependsOnValue = mentions[id].all.contains { $0.hasPrefix("$") || $0.hasPrefix("InitPlan ") }
            return Certainty(runs: above.runs && !dependsOnValue, ends: above.ends)
        default: return above
        }
    }

    /// Either side is left out, or given up after its first row, when the
    /// other one has none, unless its own rows are given without a match.
    private func certainty(belowHashJoin join: Int, isInner: Bool, _ above: Certainty) -> Certainty {
        let type = value("Join Type", of: join) ?? ""
        if isInner {
            return Certainty(runs: above.runs && ["Full", "Right", "Right Anti"].contains(type), ends: true)
        }
        let isKept = ["Full", "Left", "Anti"].contains(type)
        return Certainty(runs: above.runs && isKept, ends: above.ends && isKept)
    }

    private func buildersByReader() -> [Int: Int] {
        var builders: [Int: Int] = [:]
        for (builder, readers) in readersOfSharedResults() {
            for reader in readers { builders[reader] = builder }
        }
        return builders
    }

    func value(_ name: String, of id: Int) -> String? {
        steps[id].attributes.first { $0.name == name }?.values.first
    }
}
