/// The first five of `names` for a sentence, with "…" when there are more.
func firstNames(_ names: [String]) -> String {
    names.prefix(5).joined(separator: ", ") + (names.count > 5 ? ", …" : "")
}
