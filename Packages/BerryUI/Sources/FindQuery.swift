import Foundation

/// What the next Find bar starts with, in whichever editor it opens.
@MainActor
final class LastFind {
    static let shared = LastFind()
    var query = FindQuery()
    var replacement = ""
}

/// What is searched for in the text of a query editor.
struct FindQuery: Equatable, Sendable {
    var text = ""
    var matchesCase = false
    var wholeWords = false
    var isExpression = false

    /// The matches of a text put together again with something else in their
    /// place.
    struct Replacement: Sendable {
        /// From the start of the first match to the end of the last.
        let range: NSRange
        let text: String
        let count: Int
        /// Where the caret belongs so that it keeps its place in the text.
        let caret: Int
    }

    func compiled() throws -> NSRegularExpression {
        var pattern = text
        var options: NSRegularExpression.Options = matchesCase ? [] : .caseInsensitive
        if isExpression {
            // On its own first: "a)(b" is only valid between the parentheses
            // added below.
            _ = try NSRegularExpression(pattern: text)
            options.insert(.anchorsMatchLines)
        } else {
            // A letter with marks, as in Vietnamese, is stored as one
            // character or as several. Both look the same, so both are
            // found, and a letter is not found without the marks on it.
            let forms = [text.precomposedStringWithCanonicalMapping, text.decomposedStringWithCanonicalMapping]
            pattern = "(?:" + forms.uniqued().map(NSRegularExpression.escapedPattern).joined(separator: "|") + ")(?!\\p{M})"
        }
        if wholeWords { pattern = "(?<!\\w)(?:" + pattern + ")(?!\\w)" }
        return try NSRegularExpression(pattern: pattern, options: options)
    }

    /// Goes through the matches in order. Meant for a thread other than the
    /// main one: it takes as long as the text is, and stops when its task is
    /// cancelled.
    private func forEachMatch(
        of expression: NSRegularExpression, in text: String, within scope: NSRange?, _ body: (NSTextCheckingResult) -> Void
    ) throws {
        // What stands around the scope decides whether a word or a line
        // starts there. The progress reports are there for an expression
        // that takes long without finding anything.
        expression.enumerateMatches(
            in: text, options: [.withTransparentBounds, .withoutAnchoringBounds, .reportProgress],
            range: scope ?? NSRange(location: 0, length: text.utf16.count)
        ) { match, _, stop in
            if let match { body(match) }
            if Task.isCancelled { stop.pointee = true }
        }
        try Task.checkCancellation()
    }

    func matches(in text: String, within scope: NSRange? = nil) throws -> [NSRange] {
        var found: [NSRange] = []
        try forEachMatch(of: compiled(), in: text, within: scope) { found.append($0.range) }
        return found
    }

    /// The text for the match at `range`, or nil when there is none any more.
    func replacement(at range: NSRange, in text: String, with replacement: String) throws -> String? {
        let expression = try compiled()
        let match = expression.firstMatch(in: text, options: [.withTransparentBounds, .withoutAnchoringBounds, .anchored], range: range)
        guard let match, match.range == range else { return nil }
        return self.text(for: match, of: expression, in: text, with: isExpression ? Self.template(replacement) : replacement)
    }

    /// Nil when nothing matches.
    func replacingAll(in text: String, within scope: NSRange? = nil, with replacement: String, caret: Int = 0) throws -> Replacement? {
        let expression = try compiled(), whole = text as NSString, result = NSMutableString()
        let template = isExpression ? Self.template(replacement) : replacement
        var start: Int?, end = 0, count = 0, newCaret = caret
        try forEachMatch(of: expression, in: text, within: scope) { match in
            let new = self.text(for: match, of: expression, in: text, with: template)
            if start == nil {
                start = match.range.location
            } else {
                result.append(whole.substring(with: NSRange(location: end, length: match.range.location - end)))
            }
            result.append(new)
            end = match.range.upperBound
            count += 1
            if end <= caret {
                newCaret += (new as NSString).length - match.range.length
            } else if match.range.location < caret {
                newCaret -= caret - match.range.location
            }
        }
        return start.map {
            Replacement(range: NSRange(location: $0, length: end - $0), text: result as String, count: count, caret: newCaret)
        }
    }

    private func text(for match: NSTextCheckingResult, of expression: NSRegularExpression, in text: String, with template: String) -> String {
        isExpression ? expression.replacementString(for: match, in: text, offset: 0, template: template) : template
    }

    /// `NSRegularExpression` reads "\n" in a template as the letter n.
    private static func template(_ written: String) -> String {
        var result = "", rest = written[...]
        while let character = rest.popFirst() {
            guard character == "\\", let next = rest.popFirst() else {
                result.append(character)
                continue
            }
            switch next {
            case "n": result.append("\n")
            case "t": result.append("\t")
            default: result.append("\\\(next)")
            }
        }
        return result
    }
}
