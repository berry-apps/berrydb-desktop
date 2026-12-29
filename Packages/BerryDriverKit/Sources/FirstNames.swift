/// The first five of `names` for a sentence, with "…" when there are more.
package func firstNames(_ names: [String]) -> String {
    names.prefix(5).joined(separator: ", ") + (names.count > 5 ? ", …" : "")
}

/// The lines of `text` in one, cut with "…" behind `limit` characters.
package func linesJoined(_ text: String, limit: Int = .max) -> String {
    let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
    return line.count > limit ? line.prefix(limit) + "…" : line
}
