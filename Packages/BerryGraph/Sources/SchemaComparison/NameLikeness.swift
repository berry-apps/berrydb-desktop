/// How much alike two names are, to offer one as the new name of the other.
enum NameLikeness {
    /// The share of letter pairs two names have in common, from 0 to 1.
    static func of(_ one: String, _ other: String) -> Double {
        func pairs(_ name: String) -> Set<String> {
            let letters = Array(name.lowercased().filter { $0.isLetter || $0.isNumber })
            guard letters.count > 1 else { return Set(letters.map(String.init)) }
            return Set((1..<letters.count).map { String([letters[$0 - 1], letters[$0]]) })
        }
        let (first, second) = (pairs(one), pairs(other))
        guard !first.isEmpty, !second.isEmpty else { return 0 }
        return 2 * Double(first.intersection(second).count) / Double(first.count + second.count)
    }
}
