/// How much of the whole each step takes by itself, without the steps below.
public struct PlanWeights: Sendable, Equatable {
    public enum Basis: Sendable, Equatable {
        /// Measured by the server.
        case time
        /// Estimated by it, in a unit of its own.
        case cost
    }

    public var basis: Basis
    /// The cost or the milliseconds of the whole plan.
    public var total: Double
    /// By step, 0...1. They add up to 1.
    public var shares: [Double]
    /// Whether the share of a step rests on something the plan does not
    /// state, such as how often a step below a join runs.
    public var isApproximate: [Bool]
    /// The step with the largest share.
    public var heaviest: Int
    /// The steps with less than what is certain to be below them, which is
    /// right only for one that stops the steps below.
    var overdrawn: [Int] = []
}

public enum PlanWeighing: Sendable, Equatable {
    case weighed(PlanWeights)
    /// The server was told not to use a step and used it all the same, which
    /// it marks with a cost so high that no other counts beside it.
    case stepTurnedOff
    /// The plan has a tree for each of several statements, and not how often
    /// each of them runs.
    case severalStatements
    /// The plan has neither cost nor time, or nothing but zeros.
    case noNumbers

    public var weights: PlanWeights? {
        if case .weighed(let weights) = self { weights } else { nil }
    }
}

extension PlanGraph {
    /// Shares out measured times, each of which includes the steps below. The
    /// steps in `apart` are not part of the one above, and a step without a
    /// time has that of the steps below.
    static func weigh(timesOf steps: [PlanStep], apart: Set<Int> = []) -> PlanWeighing {
        var values = steps.map { $0.measured?.time ?? 0 }
        var below = Array(repeating: 0.0, count: steps.count)
        for step in steps.reversed() {
            // What the clock counts is rounded.
            values[step.id] = max(values[step.id], below[step.id])
            if let parent = step.parent, !apart.contains(step.id) { below[parent] += values[step.id] }
        }
        let charges = steps.map { step -> [PlanCharge] in
            guard let parent = step.parent, !apart.contains(step.id) else { return [] }
            return [PlanCharge(payer: parent, amount: values[step.id])]
        }
        return PlanWeights(basis: .time, values: values, charges: charges).map(PlanWeighing.weighed) ?? .noNumbers
    }
}

/// That the value of a step, which includes the steps below it, contains the
/// value of another.
struct PlanCharge {
    enum Certainty {
        case exact
        /// Worked out from an estimate. It takes no more than the exact ones
        /// leave.
        case estimated
        /// Whatever all the others leave.
        case remainder
    }

    /// The step that contains the value.
    var payer: Int
    /// How much, by the numbers of the plan.
    var amount: Double
    var certainty = Certainty.exact
    /// What of it remains when the payer is stopped early.
    var course = Course.even

    enum Course: Equatable {
        /// All of it, since the payer gives no row before.
        case whole
        /// `startup`, which comes before the first row, and of the rest as
        /// much as the payer gets through. The step itself runs once, also
        /// when its rows are given again.
        case streamed(startup: Double)
        /// An even part.
        case even
    }

    /// What is paid however early the payer is stopped.
    fileprivate var fixed: Double {
        switch course {
        case .whole: amount
        case .streamed(let startup): min(startup, amount)
        case .even: 0
        }
    }
}

extension PlanWeights {
    /// Shares `values`, each of which includes the steps below, out from the
    /// top down. `charges` says for every step whose value contains it; a
    /// step without any is a root.
    ///
    /// What the charges ask of a step can be more than it has: a LIMIT stops
    /// a join long before the end that its own cost is stated for. Then it
    /// gets through a part of the join only, and through the same part of the
    /// steps below, except for what they do before their first row. Nothing
    /// goes below zero, and the shares always add up to one.
    ///
    /// Nil when there is nothing to share out.
    init?(basis: Basis, values: [Double], charges: [[PlanCharge]]) {
        var claims: [[(step: Int, charge: PlanCharge)]] = Array(repeating: [], count: values.count)
        var waitsFor = charges.map(\.count)
        for (step, charges) in charges.enumerated() {
            for charge in charges { claims[charge.payer].append((step, charge)) }
        }
        /// What each step gets with the steps below it.
        var granted = Array(repeating: 0.0, count: values.count)
        /// How often each step runs, and how far it gets after its first row.
        var runs = Array(repeating: 0.0, count: values.count)
        var part = Array(repeating: 1.0, count: values.count)
        var own = granted
        var isApproximate = Array(repeating: false, count: values.count)
        var ready = values.indices.filter { charges[$0].isEmpty }
        for root in ready {
            granted[root] = values[root]
            runs[root] = 1
        }
        total = ready.reduce(0) { $0 + values[$1] }
        guard total > 0, total.isFinite else { return nil }

        var settled = 0
        while let payer = ready.popLast() {
            settled += 1
            var left = granted[payer]
            for certainty in [PlanCharge.Certainty.exact, .estimated, .remainder] {
                let charges = claims[payer].filter { $0.charge.certainty == certainty }
                let fixed = charges.reduce(0) { $0 + $1.charge.fixed } * runs[payer]
                let rest = charges.reduce(0) { $0 + $1.charge.amount - $1.charge.fixed } * runs[payer]
                let asked = fixed + rest * part[payer]
                // The server rounds what it prints, which is no reason to
                // call a number approximate.
                let isCut = asked > left * 1.01 + 0.01
                if isCut, certainty == .exact { overdrawn.append(payer) }
                var given = asked, through = part[payer], factor = 1.0
                if certainty == .remainder, asked > 0 {
                    given = left
                    factor = left / asked
                } else if asked > left {
                    given = left
                    through = rest > 0 ? max(0, (left - fixed) / rest) : 0
                    factor = fixed > left ? left / fixed : 1
                }
                for (step, charge) in charges {
                    granted[step] += factor * runs[payer] * (charge.fixed + through * (charge.amount - charge.fixed))
                    switch charge.course {
                    case .whole: runs[step] = factor * runs[payer]
                    case .streamed:
                        runs[step] = factor * runs[payer]
                        part[step] = through
                    case .even: runs[step] = values[step] > 0 ? granted[step] / values[step] : 0
                    }
                    if isApproximate[payer] || isCut || certainty != .exact { isApproximate[step] = true }
                    waitsFor[step] -= 1
                    if waitsFor[step] == 0 { ready.append(step) }
                }
                left -= given
            }
            own[payer] = max(0, left)
        }
        // Steps that are charged to each other in a circle.
        guard settled == values.count else { return nil }
        // The part of a step that shares are guessed for is a guess as well.
        for (payer, claims) in claims.enumerated()
        where claims.contains(where: { $0.charge.certainty != .exact && granted[$0.step] > 0 }) {
            isApproximate[payer] = true
        }

        self.basis = basis
        let sum = own.reduce(0, +)
        shares = own.map { $0 / sum }
        self.isApproximate = isApproximate
        heaviest = own.indices.max { own[$0] < own[$1] } ?? 0
    }
}
