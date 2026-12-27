import BerryCore
import BerryDriverKit
import Foundation

/// The numbers of one step as the table shows them.
struct PlanStepNumbers: Equatable {
    /// 0...1; nil where the plan has nothing to share out.
    var share: Double?
    /// Whether the share rests on something the plan does not state.
    var isApproximate = false
    /// Whether to point at the step as the one that takes most.
    var isHeaviest = false
    /// Whether the server expected far more rows, or far fewer.
    var isFarOff = false
    /// The share with the steps below it.
    var shareWithStepsBelow = 0.0
    var rows = Self.unknown
    /// The cost, or the time of a measured plan.
    var amount = Self.unknown

    /// What the server did not state, so that it is not taken for zero.
    private static let unknown = "–"

    init(_ step: PlanStep, basis: PlanWeights.Basis) {
        // The rows and costs of the server are kept as it states them, for
        // one run, so that they are found again in the original.
        if let measured = step.measured {
            rows = PlanNumberText.count(measured.rows)
        } else if let estimate = step.estimate {
            rows = PlanNumberText.count(estimate.rows)
        }
        switch basis {
        case .time: amount = step.measured?.time.map { PlanNumberText.time($0) } ?? Self.unknown
        case .cost: amount = step.estimate?.cost.map { PlanNumberText.cost($0) } ?? Self.unknown
        }
    }

    /// `≈82%`, `<1%`, or a dash.
    var shareText: String {
        guard let share else { return Self.unknown }
        return PlanNumberText.share(share, isApproximate: isApproximate)
    }
}

/// Numbers of a plan in the way of the reader's region.
enum PlanNumberText {
    static func share(_ share: Double, isApproximate: Bool = false, locale: Locale = .current) -> String {
        let format = FloatingPointFormatStyle<Double>.Percent(locale: locale).precision(.fractionLength(0))
        if share < 0.01 { return share > 0 ? "<" + 0.01.formatted(format) : 0.0.formatted(format) }
        // The whole beside other steps that took something would not add up.
        if isAlmostAll(share) { return ">" + 0.99.formatted(format) }
        return (isApproximate ? "≈" : "") + share.formatted(format)
    }

    /// A share within a sentence.
    static func share(_ share: Double, isApproximate: Bool, _ text: PlanSummaryText.Lookup) -> String {
        if isAlmostAll(share) {
            let percent = Self.share(0.99)
            return text("more than \(percent)")
        }
        let percent = Self.share(share)
        return isApproximate && share >= 0.01 ? text("about \(percent)") : percent
    }

    /// The last digits of a share that is all of the plan can be off.
    private static func isAlmostAll(_ share: Double) -> Bool { share >= 0.995 && share < 1 - 1e-9 }

    static func count(_ number: Double, locale: Locale = .current) -> String {
        number.formatted(.number.precision(.fractionLength(0)).locale(locale))
    }

    static func times(_ repeats: PlanRepeats, locale: Locale = .current) -> String {
        (repeats.isAtMost ? "≤ " : "") + count(repeats.times, locale: locale)
    }

    /// Small costs differ in their decimals, large ones do not.
    static func cost(_ cost: Double, locale: Locale = .current) -> String {
        // On SQL Server a statement that reads one page costs 0.0033.
        if cost > 0, cost < 0.1 { return cost.formatted(.number.precision(.significantDigits(1...2)).locale(locale)) }
        return cost.formatted(.number.precision(.fractionLength(0...(cost < 10 ? 2 : 0))).locale(locale))
    }

    static func time(_ milliseconds: Double, locale: Locale = .current) -> String {
        let number = FloatingPointFormatStyle<Double>.number.locale(locale)
        if milliseconds < 10 { return milliseconds.formatted(number.precision(.significantDigits(1...2))) + " ms" }
        if milliseconds < 1_000 { return milliseconds.formatted(number.precision(.fractionLength(0))) + " ms" }
        if milliseconds < 60_000 { return (milliseconds / 1_000).formatted(number.precision(.fractionLength(1))) + " s" }
        guard let duration = Duration(serverSeconds: milliseconds / 1_000) else {
            return milliseconds.formatted(number.notation(.scientific)) + " ms"
        }
        return duration.formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .narrow).locale(locale)
        )
    }
}
