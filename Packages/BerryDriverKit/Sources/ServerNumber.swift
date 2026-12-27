/// Conversions for numbers that a server sent. The plain ones of Swift end the
/// process for a number that is not finite or out of range.
extension FixedWidthInteger {
    /// `number` without its fraction, or nil when this type does not hold it.
    package init?(wholePartOf number: Double) {
        self.init(exactly: number.rounded(.towardZero))
    }

    /// The sum, or the nearest number of this type when it does not hold the
    /// sum.
    package func addingWithinRange(_ other: Self) -> Self {
        let (sum, isOutOfRange) = addingReportingOverflow(other)
        guard isOutOfRange else { return sum }
        return other < 0 ? .min : .max
    }
}

extension Duration {
    /// Nil for no finite number, and for more than some 30,000 years: 1e19
    /// seconds no longer fit the `Int64` of `Duration.components`.
    package init?(serverSeconds seconds: Double) {
        guard seconds.magnitude <= 1e12 else { return nil }
        self = .seconds(seconds)
    }
}
