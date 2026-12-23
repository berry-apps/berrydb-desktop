/// The loops at the right of a card for the keys that refer to their own
/// table.
enum SelfReference {
    /// Room for the largest mark, 19 points, and for the bend after it.
    static let width = 26
    static let spacing = 10

    /// How far `count` loops stick out of a card.
    static func overhang(of count: Int) -> Int {
        count == 0 ? 0 : width + spacing * (count - 1)
    }
}
