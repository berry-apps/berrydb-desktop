/// Which step each cost and time of a PostgreSQL plan is contained in.
///
/// Both include the steps below, but for one run of a step only, and a cost
/// does not say how often a step runs. The rules follow how the planner adds
/// the costs up (`src/backend/optimizer/path/costsize.c`) and where the
/// executor runs a step for the first time.
extension PostgresPlanTree {
    /// What the planner adds, up to PostgreSQL 17, to the startup cost of a
    /// step it was told not to use. Later versions count such steps apart from
    /// the cost and state it as `Disabled`.
    private static let costOfStepTurnedOff = 1e10
    /// `cpu_operator_cost` and `cpu_tuple_cost` as they are by default.
    private static let operatorCost = 0.0025
    private static let rowCost = 0.01

    mutating func weigh() -> PlanWeighing {
        spreadTimeOverProcesses()
        countRuns()
        let roots = steps.filter { $0.parent == nil }
        if roots.contains(where: { ($0.measured?.time ?? 0) > 0 }) {
            let times = steps.map { $0.measured?.time ?? 0 }
            if let weights = PlanWeights(basis: .time, values: times, charges: timeCharges(times)) {
                return .weighed(weights)
            }
        }
        if markStepsTurnedOffByCost() { return .stepTurnedOff }
        var tree = self
        tree.takeOutValuesStatedTwice()
        guard let weights = PlanWeights(
            basis: .cost, values: tree.steps.map { $0.estimate?.cost ?? 0 },
            charges: steps.indices.map { tree.costCharge(of: $0) }
        ) else { return .noNumbers }
        return .weighed(weights)
    }

    // MARK: Steps turned off

    /// Finds the steps with the extra cost and says whether there are any. A
    /// join of large tables honestly costs as much, but not before its first
    /// row.
    private mutating func markStepsTurnedOffByCost() -> Bool {
        // The server says it itself, and its costs are honest.
        guard !steps.contains(where: { $0.attributes.contains { $0.name == "Disabled" } }) else { return false }
        let found = steps.indices.filter(hasCostOfStepTurnedOff)
        for id in found { updateStep(id) { $0.isTurnedOff = true } }
        return !found.isEmpty
    }

    private func hasCostOfStepTurnedOff(_ id: Int) -> Bool {
        guard let estimate = steps[id].estimate, estimate.startupCost >= Self.costOfStepTurnedOff, canBeTurnedOff(id)
        else { return false }
        // Before its first row a step waits for the first ones from below,
        // or, to sort or to group, for all of them.
        let below = nodes[id].children.compactMap { steps[$0].estimate }
        let least = below.reduce(0) { $0 + $1.startupCost }
        let rows = below.reduce(0) { $0 + $1.rows }
        let most = below.reduce(0) { $0 + $1.cost } + rows * Self.rowCost * 10
        // With more than half of the extra cost in honest work the two
        // cannot be told apart, and the shares are not far off either.
        return estimate.startupCost - least >= Self.costOfStepTurnedOff - 1
            && most - least < Self.costOfStepTurnedOff / 2
    }

    /// Whether the server has a setting to turn such a step off, of those
    /// that add to the cost.
    private func canBeTurnedOff(_ id: Int) -> Bool {
        switch nodes[id].type {
        case "Seq Scan", "Index Scan", "Index Only Scan", "Bitmap Heap Scan", "Tid Scan", "Tid Range Scan", "Nested Loop",
            "Hash Join", "Merge Join", "Sort", "Materialize", "Gather Merge":
            true
        case "Aggregate": ["Hashed", "Mixed"].contains(value("Strategy", of: id) ?? "")
        default: false
        }
    }

    // MARK: Cost

    /// A condition that is looked at once gets a step of its own above the
    /// plan that was chosen, with a copy of its costs
    /// (`create_gating_plan` in `createplan.c`). They contain the values
    /// that are worked out first, which are listed at the upper one.
    private mutating func takeOutValuesStatedTwice() {
        for id in steps.indices where nodes[id].type == "Result" && value("One-Time Filter", of: id) != nil {
            guard let whole = steps[id].estimate else { continue }
            var values = 0.0
            for child in nodes[id].children {
                switch steps[child].role {
                case .valueBefore, .sharedResult: values += steps[child].estimate?.cost ?? 0
                default: break
                }
            }
            for child in nodes[id].children where steps[child].role == .outer {
                guard values > 0, let copy = steps[child].estimate, copy.cost == whole.cost,
                      copy.startupCost == whole.startupCost else { continue }
                updateStep(child) {
                    $0.estimate?.cost = max(0, copy.cost - values)
                    $0.estimate?.startupCost = max(0, copy.startupCost - values)
                }
            }
        }
    }

    /// Whether a step takes everything from the one below before it gives its
    /// first row.
    private func takesEverythingFirst(_ id: Int) -> Bool {
        switch nodes[id].type {
        case "Sort", "Hash", "Bitmap Heap Scan", "BitmapAnd", "BitmapOr": true
        case "Aggregate", "SetOp": value("Strategy", of: id) != "Sorted"
        default: false
        }
    }

    private func outerRows(of join: Int) -> Double {
        let outer = nodes[join].children.first { steps[$0].role == .outer }
        return max(1, outer.flatMap { steps[$0].estimate?.rows } ?? 1)
    }

    private func costCharge(of id: Int) -> [PlanCharge] {
        guard let parent = steps[id].parent, let estimate = steps[id].estimate else {
            return steps[id].parent.map { [PlanCharge(payer: $0, amount: 0)] } ?? []
        }
        let whole = PlanCharge(payer: parent, amount: estimate.cost, course: .whole)
        let once = takesEverythingFirst(parent)
            ? whole : PlanCharge(payer: parent, amount: estimate.cost, course: .streamed(startup: estimate.startupCost))
        switch steps[id].role {
        case .valueBefore, .sharedResult: return [whole]
        case .child, .outer:
            // Only the first of several inputs starts before the first row.
            guard nodes[parent].type != "Append" || nodes[parent].children.first == id else {
                return [PlanCharge(payer: parent, amount: estimate.cost)]
            }
            return [once]
        case .inner:
            // The planner reckons with ten rounds of a recursive query.
            if nodes[parent].type == "Recursive Union" {
                return [PlanCharge(payer: parent, amount: estimate.cost * 10, certainty: .estimated)]
            }
            return nodes[parent].type == "Nested Loop" ? [innerCharge(of: id, in: parent, estimate)] : [once]
        case .expression(let name):
            if isHashed(id, in: parent) { return [whole] }
            // A value in the output is worked out for each row that is given.
            // One in a condition is for each row that is looked at, a number
            // the plan does not have.
            guard !mentions[parent].outsideOutput.contains(Self.shortName(name)), let rows = steps[parent].estimate?.rows else {
                return [PlanCharge(payer: parent, amount: estimate.cost, certainty: .remainder)]
            }
            return [PlanCharge(payer: parent, amount: estimate.cost * max(1, rows), certainty: .estimated)]
        }
    }

    /// The inner side of a nested loop, which runs once for each row of the
    /// outer one.
    private func innerCharge(of id: Int, in join: Int, _ estimate: PlanEstimate) -> PlanCharge {
        let runs = outerRows(of: join)
        guard runs > 1 else {
            return PlanCharge(payer: join, amount: estimate.cost, course: .streamed(startup: estimate.startupCost))
        }
        switch nodes[id].type {
        case "Materialize", "Sort":
            // Goes through the rows it kept.
            let again = Self.operatorCost * estimate.rows
            return PlanCharge(
                payer: join, amount: estimate.cost + (runs - 1) * again, certainty: .estimated,
                course: .streamed(startup: estimate.startupCost)
            )
        case "Function Scan", "Hash Join":
            // The function is not called again, and the table in memory is
            // not filled again.
            let again = max(0, estimate.cost - estimate.startupCost)
            return PlanCharge(payer: join, amount: estimate.cost + (runs - 1) * again, certainty: .estimated)
        case "Memoize":
            // How many lookups it saves is part of the cost of the join and
            // stated nowhere, so take what the join does not use itself.
            let outer = nodes[join].children.first { steps[$0].role == .outer }
            let others = (outer.flatMap { steps[$0].estimate?.cost } ?? 0)
                + Self.rowCost * (steps[join].estimate?.rows ?? 0)
            let left = (steps[join].estimate?.cost ?? 0) - others
            return PlanCharge(payer: join, amount: max(estimate.cost, left), certainty: .estimated)
        default:
            return PlanCharge(payer: join, amount: estimate.cost * runs, certainty: .estimated)
        }
    }

    /// How often the planner expects each step to run.
    private mutating func countRuns() {
        for id in steps.indices where steps[id].estimate != nil {
            let runs = expectedRuns(of: id)
            updateStep(id) { $0.estimate?.runs = runs }
        }
    }

    private func expectedRuns(of id: Int) -> Double? {
        guard let parent = steps[id].parent else { return 1 }
        guard let above = steps[parent].estimate?.runs else { return nil }
        switch steps[id].role {
        case .valueBefore, .sharedResult: return above
        case .expression:
            guard !isHashed(id, in: parent) else { return above }
            let charge = costCharge(of: id).first
            return charge?.certainty == .estimated ? steps[parent].estimate.map { above * max(1, $0.rows) } : nil
        case .child, .outer, .inner: break
        }
        switch nodes[parent].type {
        case "Nested Loop" where steps[id].role == .inner: return above * outerRows(of: parent)
        case "Recursive Union" where steps[id].role == .inner, "Memoize": return nil
        // Reads once and keeps the rows. What it reads can depend on the row
        // of a join further up, and then it reads again; the plan does not
        // tell the two apart.
        case "Materialize", "Sort", "Hash": return above == 1 ? 1 : nil
        default: return above
        }
    }

    // MARK: Time

    /// Up to here a time is the sum of all processes that ran the step. They
    /// ran side by side, and the Gather above waited only once.
    private mutating func spreadTimeOverProcesses() {
        var processes = Array(repeating: 1.0, count: steps.count)
        for id in steps.indices {
            guard let parent = steps[id].parent else { continue }
            processes[id] = processes[parent]
            if steps[parent].operation == .gather {
                let runs = steps[parent].measured?.runs ?? 0
                switch steps[id].role {
                // Worked out before the other processes start.
                case .valueBefore, .sharedResult: processes[id] = 1
                default: processes[id] = runs > 0 ? max(1, (steps[id].measured?.runs ?? 0) / runs) : 1
                }
            }
            if processes[id] > 1, let time = steps[id].measured?.time {
                updateStep(id) { $0.measured?.time = time / processes[id] }
            }
        }
    }

    private func timeCharges(_ times: [Double]) -> [[PlanCharge]] {
        let readersByBuilder = readersOfSharedResults()
        var users: [String: [Int]] = [:]
        for id in steps.indices {
            for name in mentions[id].all { users[name, default: []].append(id) }
        }
        return steps.indices.map { id in
            guard let parent = steps[id].parent else { return [] }
            switch steps[id].role {
            case .sharedResult:
                // Built bit by bit by whoever reads on first. Without a
                // reader it runs after the plan, so its time is not in there.
                let readers = readersByBuilder[id] ?? []
                let total = readers.reduce(0) { $0 + times[$1] }
                return readers.map { reader in
                    PlanCharge(
                        payer: reader, amount: total > 0 ? times[id] * (times[reader] / total) : 0,
                        certainty: readers.count == 1 ? .exact : .estimated
                    )
                }
            case .valueBefore(let name): return [chargeForValue(id, named: name, of: parent, users, times)]
            case .child, .outer, .inner, .expression:
                let isAverage = steps[parent].operation == .gather
                    && (steps[id].measured?.runs ?? 0) > (steps[parent].measured?.runs ?? 0)
                return [PlanCharge(payer: parent, amount: times[id], certainty: isAverage ? .estimated : .exact)]
            }
        }
    }

    /// By the step that builds a shared result, the steps that read it.
    func readersOfSharedResults() -> [Int: [Int]] {
        /// By name and the step above.
        var builders: [String: [Int: Int]] = [:]
        for step in steps {
            if case .sharedResult(let name) = step.role, let parent = step.parent { builders[name, default: [:]][parent] = step.id }
        }
        var readers: [Int: [Int]] = [:]
        for step in steps where nodes[step.id].type == "CTE Scan" {
            guard let candidates = step.object.flatMap({ builders[$0.name] }) else { continue }
            // Queries inside each other can use one name twice; the closest
            // one counts.
            // It can also be the reader itself, when it is all of its query.
            var above: Int? = step.id
            while let owner = above {
                if let builder = candidates[owner], owner == step.id || builder < step.id {
                    readers[builder, default: []].append(step.id)
                    break
                }
                above = steps[owner].parent
            }
        }
        return readers
    }

    /// A value is worked out when a step first asks for it, and that step's
    /// time contains it. The plan lists it below the step at the top of its
    /// query.
    private func chargeForValue(
        _ id: Int, named name: String, of owner: Int, _ users: [String: [Int]], _ times: [Double]
    ) -> PlanCharge {
        // The steps of a subtree follow each other.
        let users = Self.namesOfValue(name).flatMap { users[$0] ?? [] }.filter { user in
            user > owner && user < ends[owner] && !(id..<ends[id]).contains(user) && times[user] >= times[id]
        }
        // A step above the user can mention the value because it passes it
        // on, and its time is longer.
        guard let user = users.min(by: { (times[$0], -steps[$0].depth, $0) < (times[$1], -steps[$1].depth, $1) }) else {
            return PlanCharge(payer: owner, amount: times[id], certainty: times[id] > 0 ? .estimated : .exact)
        }
        // Other processes get the value from the Gather that starts them.
        var above: Int? = user
        while let step = above, step != owner {
            if steps[step].operation == .gather { return PlanCharge(payer: step, amount: times[id]) }
            above = steps[step].parent
        }
        return PlanCharge(payer: user, amount: times[id])
    }

    /// How conditions refer to a value: `$0` for `InitPlan 1 (returns $0)`,
    /// and since PostgreSQL 17 `(InitPlan 1).col1` for `InitPlan 1`.
    private static func namesOfValue(_ name: String) -> [String] {
        let short = shortName(name)
        guard short != name else { return [name] }
        return name.dropFirst(short.count).split { "(), ".contains($0) }.filter { $0.hasPrefix("$") }.map(String.init)
    }
}
