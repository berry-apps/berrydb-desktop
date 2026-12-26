/// A BSON Decimal128: an IEEE 754-2008 decimal of 34 digits, kept as the 128
/// bits the server stores so that `1.0` and `1.00` stay different values.
/// Text conversion follows
/// https://github.com/mongodb/specifications/blob/master/source/bson-decimal128/decimal128.md
public struct Decimal128: Sendable, Hashable, CustomStringConvertible {
    public let high: UInt64
    public let low: UInt64

    private static let signBit: UInt64 = 1 << 63
    private static let infinity: UInt64 = 0x7800_0000_0000_0000
    private static let nan: UInt64 = 0x7C00_0000_0000_0000
    private static let exponentBias = 6176
    private static let exponents = -6176...6111
    private static let maximumDigits = 34
    private static let maximumCoefficient: UInt128 = 9_999_999_999_999_999_999_999_999_999_999_999

    public init(high: UInt64, low: UInt64) {
        self.high = high
        self.low = low
    }

    /// Nil when `text` is not a number, or is one that 34 digits and the
    /// exponent range cannot hold exactly.
    public init?(_ text: String) {
        var rest = Substring(text)
        let isNegative = rest.first == "-"
        if isNegative || rest.first == "+" { rest.removeFirst() }
        let sign = isNegative ? Self.signBit : 0

        switch rest.lowercased() {
        case "nan": self.init(high: Self.nan, low: 0); return
        case "inf", "infinity": self.init(high: sign | Self.infinity, low: 0); return
        default: break
        }

        var exponent = 0
        if let mark = rest.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            guard let value = Int(rest[rest.index(after: mark)...]) else { return nil }
            // Far outside the range either way, and safe to add to.
            exponent = min(max(value, -1_000_000_000), 1_000_000_000)
            rest = rest[..<mark]
        }
        let parts = rest.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let fraction = parts.count == 2 ? parts[1] : ""
        guard let whole = parts.first, !(whole.isEmpty && fraction.isEmpty),
              (whole + fraction).utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) })
        else { return nil }
        exponent -= fraction.count
        var digits = String((whole + fraction).drop { $0 == "0" })

        if digits.isEmpty {
            exponent = min(max(exponent, Self.exponents.lowerBound), Self.exponents.upperBound)
        }
        // Zeros move between the digits and the exponent without changing
        // the value; anything else would round it.
        while digits.count > Self.maximumDigits || (!digits.isEmpty && exponent < Self.exponents.lowerBound) {
            guard digits.last == "0" else { return nil }
            digits.removeLast()
            exponent += 1
        }
        while exponent > Self.exponents.upperBound {
            guard digits.count < Self.maximumDigits else { return nil }
            digits.append("0")
            exponent -= 1
        }
        guard Self.exponents.contains(exponent), let coefficient = UInt128(digits.isEmpty ? "0" : digits) else {
            return nil
        }
        self.init(
            high: sign | UInt64(exponent + Self.exponentBias) << 49 | UInt64(coefficient >> 64),
            low: UInt64(truncatingIfNeeded: coefficient)
        )
    }

    public var description: String {
        let sign = high & Self.signBit == 0 ? "" : "-"
        if high & Self.nan == Self.nan { return "NaN" }
        if high & Self.nan == Self.infinity { return sign + "Infinity" }

        // With both bits after the sign set, the encoding implies a
        // coefficient beyond 34 digits, which IEEE 754-2008 reads as zero.
        let isOversized = (high >> 61) & 0b11 == 0b11
        let exponent = Int((high >> (isOversized ? 47 : 49)) & 0x3FFF) - Self.exponentBias
        var coefficient = isOversized ? 0 : UInt128(high & 0x1_FFFF_FFFF_FFFF) << 64 | UInt128(low)
        if coefficient > Self.maximumCoefficient { coefficient = 0 }

        let digits = String(coefficient)
        let adjusted = exponent + digits.count - 1
        guard exponent <= 0, adjusted >= -6 else {
            let fraction = digits.count > 1 ? "." + digits.dropFirst() : ""
            return "\(sign)\(digits.prefix(1))\(fraction)E\(adjusted < 0 ? "" : "+")\(adjusted)"
        }
        guard exponent < 0 else { return sign + digits }
        let padded = String(repeating: "0", count: max(0, 1 - exponent - digits.count)) + digits
        return "\(sign)\(padded.dropLast(-exponent)).\(padded.suffix(-exponent))"
    }
}
