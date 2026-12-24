/// The names of values and subqueries in the attributes of a step.
///
/// Looking for each name in the text of every step takes time that grows with
/// the square of a plan: 300 values took a second. So the texts are gone
/// through once.
struct PostgresPlanMentions {
    /// `$1`, `InitPlan 1`, `SubPlan 1` and `hashed SubPlan 1`. The numbers can
    /// also be names, such as `expr_1`.
    private(set) var all: Set<String> = []
    /// Those outside the list of columns the step gives.
    private(set) var outsideOutput: Set<String> = []

    init(_ attributes: [PlanAttribute]) {
        for attribute in attributes where attribute.name != "Subplan Name" {
            for value in attribute.values {
                Self.read(value) { name in
                    all.insert(name)
                    if attribute.name != "Output" { outsideOutput.insert(name) }
                }
            }
        }
    }

    private static func read(_ text: String, _ found: (String) -> Void) {
        // Few texts have any, and looking for two characters is quick.
        guard text.utf8.contains(where: { $0 == UInt8(ascii: "$") || $0 == UInt8(ascii: "P") }) else { return }
        var words: (Substring, Substring) = ("", "")
        for word in text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") }) {
            if word.hasPrefix("$") { found(String(word)) }
            if words.1 == "InitPlan" || words.1 == "SubPlan" {
                found("\(words.1) \(word)")
                if words.0 == "hashed" { found("hashed \(words.1) \(word)") }
            }
            words = (words.1, word)
        }
    }
}
