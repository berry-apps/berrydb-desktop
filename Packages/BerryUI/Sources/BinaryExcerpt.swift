import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// The bytes of a binary field as a line of text. A file can hold megabytes,
/// so only the digits that are shown are ever written.
struct BinaryExcerpt: Equatable, Sendable {
    let subtype: UInt8
    let bytes: Data

    /// Nil for a value that is no binary one or has a form of its own, as a
    /// vector and a UUID have.
    init?(_ value: BerryDocument) {
        switch value {
        case .binary, .bson(.binary): break
        default: return nil
        }
        guard let parts = value.binaryParts, !(parts.subtype == 4 && parts.bytes.count == 16) else { return nil }
        subtype = parts.subtype
        bytes = parts.bytes
    }

    /// At most `room` digits, from the byte at `place` on. The size stands in
    /// front, since it tells two files apart better than the digits do.
    func text(from place: Int = 0, room: Int) -> String {
        let rest = bytes.dropFirst(place)
        let shown = rest.prefix(room / 2)
        let digits = SQLQuoting.hex(shown, prefix: place > 0 ? "…" : "0x", suffix: shown.count < rest.count ? "…" : "")
        if subtype == 0, bytes.count <= 8 { return digits }
        var parts = [L("Bytes: \(bytes.count)")]
        if subtype != 0 { parts.append(L("Subtype: \(Int(subtype))")) }
        parts.append(digits)
        return parts.joined(separator: " · ")
    }

    /// How many bytes all of `values` start with, or 0 when none differs.
    static func commonCount(_ values: [BinaryExcerpt]) -> Int {
        guard let first = values.first?.bytes, values.contains(where: { $0.bytes != first }) else { return 0 }
        var count = first.count
        for value in values.dropFirst() { count = min(count, commonCount(first, value.bytes)) }
        return count
    }

    private static func commonCount(_ one: Data, _ other: Data) -> Int {
        let shared = min(one.count, other.count)
        return one.withUnsafeBytes { (first: UnsafeRawBufferPointer) -> Int in
            other.withUnsafeBytes { (second: UnsafeRawBufferPointer) -> Int in
                (0..<shared).first { first[$0] != second[$0] } ?? shared
            }
        }
    }
}
