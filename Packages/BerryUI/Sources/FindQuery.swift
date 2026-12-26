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

    /// A search is given up after this long: an expression can need more
    /// steps than there is time for, on a line of forty letters.
    static let limit = Duration.seconds(5)
    struct TookTooLong: Error {}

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
            // `==` takes the two forms for the same text.
            var forms = [text.precomposedStringWithCanonicalMapping, text.decomposedStringWithCanonicalMapping]
            if forms[0].utf16.elementsEqual(forms[1].utf16) { forms.removeLast() }
            pattern = "(?:" + forms.map(NSRegularExpression.escapedPattern).joined(separator: "|") + ")(?!\\p{M})"
        }
        if wholeWords { pattern = "(?<!\\w)(?:" + pattern + ")(?!\\w)" }
        return try NSRegularExpression(pattern: pattern, options: options)
    }

    /// Goes through the matches in order. Meant for a thread other than the
    /// main one: it takes as long as the text is, and stops when its task is
    /// cancelled.
    private func forEachMatch(
        of expression: NSRegularExpression, in text: String, within scope: NSRange?, limit: Duration, _ body: (NSTextCheckingResult) -> Void
    ) throws {
        let end = ContinuousClock.now + limit
        var isLate = false
        // What stands around the scope decides whether a word or a line
        // starts there. The progress reports are there for an expression
        // that takes long without finding anything.
        expression.enumerateMatches(
            in: text, options: [.withTransparentBounds, .withoutAnchoringBounds, .reportProgress],
            range: scope ?? NSRange(location: 0, length: text.utf16.count)
        ) { match, _, stop in
            if let match { body(match) }
            isLate = ContinuousClock.now > end
            if isLate || Task.isCancelled { stop.pointee = true }
        }
        try Task.checkCancellation()
        if isLate { throw TookTooLong() }
    }

    func matches(in text: String, within scope: NSRange? = nil, limit: Duration = FindQuery.limit) throws -> [NSRange] {
        var found: [NSRange] = []
        try forEachMatch(of: compiled(), in: text, within: scope, limit: limit) { found.append($0.range) }
        return found
    }

    /// The text for the match at `range`, or nil when there is none any more.
    func replacement(at range: NSRange, in text: String, with replacement: String) throws -> String? {
        let expression = try compiled()
        let match = expression.firstMatch(in: text, options: [.withTransparentBounds, .withoutAnchoringBounds, .anchored], range: range)
        guard let match, match.range == range else { return nil }
        return self.text(for: match, of: expression, in: text, with: template(replacement))
    }

    /// The matches put together again with `replacement` in their place:
    /// the text from the start of the first match to the end of the last.
    /// Nil when nothing matches.
    func replacingAll(
        in text: String, within scope: NSRange? = nil, with replacement: String, limit: Duration = FindQuery.limit
    ) throws -> (range: NSRange, text: String, count: Int)? {
        let expression = try compiled(), whole = text as NSString, result = NSMutableString(), put = template(replacement)
        var start: Int?, end = 0, count = 0
        try forEachMatch(of: expression, in: text, within: scope, limit: limit) { match in
            let new = self.text(for: match, of: expression, in: text, with: put)
            if start == nil {
                start = match.range.location
            } else {
                result.append(whole.substring(with: NSRange(location: end, length: match.range.location - end)))
            }
            result.append(new)
            end = match.range.upperBound
            count += 1
        }
        return start.map { (NSRange(location: $0, length: end - $0), result as String, count) }
    }

    /// The replacement as `NSRegularExpression` is to get it. In an
    /// expression `\n`, `\t` and `\r` are a line break, a tab and a
    /// return, as in other editors: by itself it puts the letters n, t and r
    /// (seen on macOS 27.3). Every other pair, such as `\\` and `\$`, is
    /// left for it.
    private func template(_ replacement: String) -> String {
        guard isExpression else { return replacement }
        let breaks: [Character: String] = ["n": "\n", "t": "\t", "r": "\r"]
        var result = "", isEscaped = false
        for character in replacement {
            if isEscaped {
                result += breaks[character] ?? "\\\(character)"
            } else if character != "\\" {
                result.append(character)
            }
            isEscaped = !isEscaped && character == "\\"
        }
        return isEscaped ? result + "\\" : result
    }

    private func text(for match: NSTextCheckingResult, of expression: NSRegularExpression, in text: String, with template: String) -> String {
        isExpression ? expression.replacementString(for: match, in: text, offset: 0, template: template) : template
    }
}
