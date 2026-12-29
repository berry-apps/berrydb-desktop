/// How far a number has come that rises until work stops, in steps.
///
/// With the number itself every answer would be old after a day. Without the
/// steps, a finding that was set aside at 52% would stay out of sight at 99%.
enum LimitStep: Int, CaseIterable {
    case half = 50, threeQuarters = 75, nearlyAll = 90

    /// A share below the first step stands with it.
    init(percent: Int) {
        self = Self.allCases.last { percent >= $0.rawValue } ?? .half
    }

    /// Nil for the last one.
    var next: LimitStep? { Self.allCases.first { $0.rawValue > rawValue } }
}

/// What a text about a finding was written for, where that is not known to be
/// the step of the limit that its number has reached now.
public struct LimitRise: Sendable, Equatable {
    /// How much of the limit was used then, in percent. Nil when that is not
    /// known, as for a text of an earlier version.
    public let then: Int?
    public let now: Int
    /// Whether the type or the limit was another one, so that `then` is a
    /// share of something else.
    public let isOfAnotherLimit: Bool

    public init(then: Int?, now: Int, isOfAnotherLimit: Bool = false) {
        self.then = then
        self.now = now
        self.isOfAnotherLimit = isOfAnotherLimit
    }
}

extension Finding {
    /// How much of its limit the number has used, in percent and rounded down,
    /// as `FindingWords` says it. Nil for a finding about anything else.
    public var usedPercent: Int? {
        let used: Double? = switch detail {
        case .keyNearLimit(_, _, _, let share, _): share
        // Two transactions can be told apart up to about 2.1 billion others
        // (https://www.postgresql.org/docs/current/routine-vacuuming.html#VACUUM-FOR-WRAPAROUND).
        case .oldTransactionIDs(let age): Double(age) / 2_147_483_648
        default: nil
        }
        // 0.57 * 100 is a little less than 57.
        return used.map { Int((min(max($0, 0), 1) * 100 + 1e-9).rounded(.down)) }
    }

    /// Once so much of the limit is used, in percent, the finding is open again
    /// though it was set aside now. Nil where that does not happen.
    public var opensAgainAtPercent: Int? { usedPercent.flatMap { LimitStep(percent: $0).next?.rawValue } }
}
